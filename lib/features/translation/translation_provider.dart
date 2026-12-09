import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../../core/audio/audio_service.dart';
import '../../core/audio/onboard_tts_service.dart';
import '../../core/audio/playout_scheduler.dart';
import '../../core/audio/wav_file_writer.dart';
import '../../core/logging/app_logger.dart';
import '../../core/platform/android_platform.dart';
import '../../core/network/soniox_realtime_translation_service.dart';
import '../../core/network/soniox_region.dart' show SonioxRegionDetector, SonioxKeyCheck;
import '../../core/storage/settings_repository.dart';
import '../../core/translation/glossary.dart';
import 'speech_resume.dart';
import 'transcript_model.dart';

/// Translation status shown on the home screen (localized there).
enum TranslationStatus {
  idle,
  connecting,
  active,
  finishing,
  connectionError,
  reconnecting,
  disconnected,
  checkingKey,
  keyRejected,
  noApiKey,
  initializing,
  startFailed,
  micPermissionDenied,
  stopping,
}

class TranslationProvider extends ChangeNotifier {
  final SettingsRepository settingsRepository;
  final SonioxRealtimeTranslationService translationService;
  final AudioService audioService;
  final OnboardTtsService onboardTtsService;
  final SonioxRegionDetector regionDetector;
  final PlayoutScheduler playoutScheduler;

  StreamSubscription? _audioRecordSubscription;
  WavFileWriter? _micRecorder;
  StreamSubscription? _audioPlaybackSubscription;
  StreamSubscription? _transcriptSubscription;
  StreamSubscription? _transcriptUpdateSubscription;
  StreamSubscription? _networkStateSubscription;
  StreamSubscription? _audioLevelSubscription;
  StreamSubscription? _bufferStatusSubscription;
  StreamSubscription? _speechReconnectingSubscription;
  DateTime _lastStatusNotify = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _statsTimer;

  /// Interval of the session statistics line in the log.
  static const Duration statsLogInterval = Duration(minutes: 1);

  bool _isTranslating = false;
  TranslationStatus _status = TranslationStatus.idle;
  String? _statusError;
  final TranscriptModel _targetTranscript = TranscriptModel();
  final TranscriptModel _sourceTranscript = TranscriptModel();
  double _audioLevel = 0.0;
  bool _enableSourceTranscription = false;
  bool _speechEnabled = false;
  String _ttsEngine = 'soniox';
  String _sentenceBuffer = '';
  Timer? _sentenceInactivityTimer;
  TranslationConnectionState _connectionState =
      TranslationConnectionState.disconnected;
  int _reconnectAttempts = 0;
  bool _reconnecting = false;

  /// The provider itself is waiting for `connect`; its failure is handled there, not through
  /// the connection state events it causes.
  bool _connectInProgress = false;
  DateTime? _connectedAt;
  bool _isStopping = false;

  bool get isTranslating => _isTranslating;
  /// Current status; the UI renders it in the user's language.
  TranslationStatus get status => _status;

  /// Error text for [TranslationStatus.startFailed].
  String? get statusError => _statusError;

  int get reconnectAttempt => _reconnectAttempts;

  /// When the current session first went live (kept across reconnects); null when not running.
  DateTime? get liveSince => _liveSince;
  DateTime? _liveSince;
  static const int maxReconnectAttempts = 8;

  /// A connection that held this long counts as stable: the next loss starts at attempt 1.
  static const Duration stableConnection = Duration(seconds: 30);

  /// Wait before reconnect [attempt] (1-based): 1, 2, 4, 8, then 15 s.
  static Duration reconnectDelay(int attempt) =>
      Duration(seconds: attempt >= 5 ? 15 : 1 << (attempt - 1));
  String get targetTranscript => _targetTranscript.text;
  String get sourceTranscript => _sourceTranscript.text;
  double get audioLevel => _audioLevel;
  bool get enableSourceTranscription => _enableSourceTranscription;

  /// Translation is read aloud (otherwise text only). Off by default; switchable while live.
  bool get speechEnabled => _speechEnabled;

  /// The speech (TTS) connection is being replaced; the translated text keeps coming.
  bool get speechReconnecting => _speechEnabled && translationService.speechReconnecting;
  TranslationConnectionState get connectionState => _connectionState;

  double get phoneBufferSeconds =>
      playoutScheduler.backlogSeconds;
  double get audioInFlightSeconds => phoneBufferSeconds;
  double get targetDelaySeconds => playoutScheduler.targetDelaySeconds;
  double get currentPlaybackSpeed => playoutScheduler.currentPlaybackSpeed;
  int get lateSegmentsDropped => playoutScheduler.lateSegmentsDropped;
  bool get hasRecentLateDrop => playoutScheduler.hasRecentLateDrop;
  double get ttsLatencySeconds => playoutScheduler.ttsLatencySeconds;
  double get translationLatencySeconds => translationService.translationLatencySeconds;
  bool get isPreRolling => playoutScheduler.isPreRolling;

  TranslationProvider({
    required this.settingsRepository,
    required this.translationService,
    required this.audioService,
    OnboardTtsService? onboardTtsService,
    PlayoutScheduler? playoutScheduler,
    SonioxRegionDetector? regionDetector,
  })  : onboardTtsService = onboardTtsService ?? OnboardTtsService(),
        regionDetector = regionDetector ?? SonioxRegionDetector(),
        playoutScheduler = playoutScheduler ?? PlayoutScheduler(output: audioService.createPcmOutput()) {
    audioService.isPlaybackActive = () => this.playoutScheduler.backlogSeconds > 0;
    // A TTS stream cut off by a connection loss is synthesized again if nothing of it played yet.
    translationService.discardUnplayedAudio = this.playoutScheduler.discardSegment;
    _initListeners();
    _loadSettings();
  }

  void _loadSettings() {
    settingsRepository.getOutputGain().then((gain) {
      playoutScheduler.outputGain = gain;
    });
    settingsRepository.getEnableSourceTranscription().then((enabled) {
      _enableSourceTranscription = enabled;
      notifyListeners();
    });
    settingsRepository.getTtsEngine().then((engine) {
      _ttsEngine = engine;
    });
    settingsRepository.getSpeechEnabled().then((enabled) {
      _speechEnabled = enabled;
      notifyListeners();
    });
  }

  void _initListeners() {
    _networkStateSubscription = translationService.onStateChanged.listen((state) {
      _connectionState = state;
      switch (state) {
        case TranslationConnectionState.connecting:
          _status = TranslationStatus.connecting;
          break;
        case TranslationConnectionState.connected:
          _liveSince ??= DateTime.now();
          _connectedAt = DateTime.now();
          _status = TranslationStatus.active;
          break;
        case TranslationConnectionState.closing:
          _status = TranslationStatus.finishing;
          break;
        case TranslationConnectionState.closed:
        case TranslationConnectionState.disconnected:
          if (_connectInProgress) return;
          if (_isTranslating && !_isStopping) {
            _handleUnexpectedDisconnect();
          } else {
            _status = TranslationStatus.idle;
            _isTranslating = false;
            _enableWakeLock(false);
          }
          break;
        case TranslationConnectionState.error:
          if (_connectInProgress) return;
          if (_isTranslating && !_isStopping) {
            _handleUnexpectedDisconnect();
          } else {
            _status = TranslationStatus.connectionError;
            _isTranslating = false;
            _enableWakeLock(false);
          }
          break;
      }
      notifyListeners();
    });

    _speechReconnectingSubscription =
        translationService.onSpeechReconnectingChanged.listen((_) => notifyListeners());

    // Playout status changes up to 20x/s; throttle UI rebuilds.
    _bufferStatusSubscription = playoutScheduler.onStatusChanged.listen((_) {
      final now = DateTime.now();
      if (now.difference(_lastStatusNotify).inMilliseconds >= 200) {
        _lastStatusNotify = now;
        notifyListeners();
      }
    });

    _audioPlaybackSubscription =
        translationService.onAudioDelta.listen((delta) {
      if (_ttsEngine == 'soniox' && _speechEnabled) {
        if (delta.measuredLatencySeconds != null && delta.measuredLatencySeconds! > 0) {
          playoutScheduler.reportSectionLatency(delta.measuredLatencySeconds!);
        }
        playoutScheduler.addChunk(
          SequencedAudioDelta(
            bytes: delta.bytes,
            sampleRate: delta.sampleRate,
            sequenceNumber: delta.sequenceNumber,
            streamId: delta.streamId,
            isLastInStream: delta.isLastInStream,
            boundary: delta.boundary,
          ),
        );
      }
    });

    // Final translated text only (drives onboard TTS).
    _transcriptSubscription =
        translationService.onTranscriptDelta.listen((textDelta) {
      if (_ttsEngine == 'onboard' && _speechEnabled) {
        _sentenceBuffer += textDelta;
        _restartSentenceInactivityTimer();
        _processSentenceBuffer(force: false);
      }
    });

    // UI transcripts: final text + provisional tail (no duplication of non-final tokens).
    _transcriptUpdateSubscription =
        translationService.onTranscriptUpdate.listen((update) {
      final model = update.isSource ? _sourceTranscript : _targetTranscript;
      if (update.finalText.isEmpty && update.provisionalText == model.provisionalText) return;
      model.apply(finalText: update.finalText, provisionalText: update.provisionalText);
      notifyListeners();
    });

    _audioLevelSubscription = audioService.audioLevelStream.listen((level) {
      _audioLevel = level;
      notifyListeners();
    });
  }

  void _restartSentenceInactivityTimer() {
    _sentenceInactivityTimer?.cancel();
    _sentenceInactivityTimer = Timer(const Duration(milliseconds: 1200), () {
      if (_sentenceBuffer.trim().isNotEmpty) {
        _processSentenceBuffer(force: true);
      }
    });
  }

  void _processSentenceBuffer({bool force = false}) {
    if (force) {
      _sentenceInactivityTimer?.cancel();
      _sentenceInactivityTimer = null;
      final sentence = _sentenceBuffer.trim();
      _sentenceBuffer = '';
      if (sentence.isNotEmpty) {
        onboardTtsService.speak(sentence);
      }
      return;
    }

    while (_sentenceBuffer.isNotEmpty) {
      int sentenceIndex = -1;
      for (int i = 0; i < _sentenceBuffer.length; i++) {
        final char = _sentenceBuffer[i];
        if (char == '.' || char == '!' || char == '?' || char == '\n' || char == '…') {
          sentenceIndex = i;
          break;
        }
      }

      if (sentenceIndex != -1) {
        final sentence = _sentenceBuffer.substring(0, sentenceIndex + 1).trim();
        _sentenceBuffer = _sentenceBuffer.substring(sentenceIndex + 1);
        if (sentence.isNotEmpty) {
          onboardTtsService.speak(sentence);
        }
        continue;
      }

      // Check for clause punctuation boundaries if clause has enough words or length
      int clauseIndex = -1;
      for (int i = 0; i < _sentenceBuffer.length; i++) {
        final char = _sentenceBuffer[i];
        if (char == ',' || char == ';' || char == ':' || char == '—' || char == '-' || char == '»' || char == '"') {
          final candidate = _sentenceBuffer.substring(0, i + 1).trim();
          final wordCount = candidate.split(RegExp(r'\s+')).length;
          if (wordCount >= 5 || candidate.length >= 18) {
            clauseIndex = i;
            break;
          }
        }
      }

      if (clauseIndex != -1) {
        final clause = _sentenceBuffer.substring(0, clauseIndex + 1).trim();
        _sentenceBuffer = _sentenceBuffer.substring(clauseIndex + 1);
        if (clause.isNotEmpty) {
          onboardTtsService.speak(clause);
        }
        continue;
      }

      // If buffer accumulated >= 8 words without punctuation, flush up to last space
      final words = _sentenceBuffer.trim().split(RegExp(r'\s+'));
      if (words.length >= 8) {
        int lastSpace = _sentenceBuffer.lastIndexOf(' ');
        if (lastSpace != -1) {
          final chunk = _sentenceBuffer.substring(0, lastSpace + 1).trim();
          _sentenceBuffer = _sentenceBuffer.substring(lastSpace + 1);
          if (chunk.isNotEmpty) {
            onboardTtsService.speak(chunk);
          }
          continue;
        }
      }

      break;
    }
  }

  /// The connection was lost while translating: reconnect within the session, with growing
  /// waits, and stop only after [maxReconnectAttempts] failed attempts in a row.
  /// Whether Android accepted the foreground service that keeps translation alive in the
  /// background. Without it the app may be frozen or killed as soon as it leaves the screen.
  Future<void> _logForegroundServiceStart() async {
    final status = await AndroidPlatform.foregroundServiceStatusAfterStart();
    if (status == null) return;
    final ok = status.running && status.notificationVisible;
    AppLogger.log(
      status.running
          ? 'Foreground service running${status.hiddenReason != null ? ', but ${status.hiddenReason}' : ''}'
          : 'Translation will stop when the app leaves the screen: $status',
      tag: 'TranslationProvider',
      level: ok ? LogLevel.info : LogLevel.warning,
    );
  }

  /// One line with the session totals (connection, mic, playout): the routine per-sentence
  /// lines roll over in long sessions, these show the trend.
  void _logStats() {
    final since = _liveSince;
    final live = since == null ? '-' : '${DateTime.now().difference(since).inMinutes} min';
    final speech = _speechEnabled && _ttsEngine == 'soniox' ? ' | ${playoutScheduler.statsSummary}' : '';
    final service = AndroidPlatform.isAndroid ? AndroidPlatform.foregroundServiceStatus() : Future.value(null);
    // The service state belongs in this line too: it can be stopped by the system later.
    service.then((status) {
      AppLogger.log(
        'Session stats: live $live | ${translationService.statsSummary}$speech'
        '${status != null ? ' | $status' : ''}',
        tag: 'TranslationProvider',
        level: status == null || status.running ? LogLevel.info : LogLevel.warning,
      );
    });
  }

  Future<void> _handleUnexpectedDisconnect() async {
    if (!_isTranslating || _isStopping || _reconnecting) return;
    _reconnecting = true;
    try {
      final connectedAt = _connectedAt;
      if (connectedAt != null && DateTime.now().difference(connectedAt) >= stableConnection) {
        _reconnectAttempts = 0;
      }
      _connectedAt = null;

      while (_reconnectAttempts < maxReconnectAttempts) {
        _reconnectAttempts++;
        AppLogger.warning(
          'Connection lost; reconnect attempt $_reconnectAttempts/$maxReconnectAttempts in '
          '${reconnectDelay(_reconnectAttempts).inSeconds}s',
          tag: 'TranslationProvider',
        );
        _status = TranslationStatus.reconnecting;
        notifyListeners();

        await Future.delayed(reconnectDelay(_reconnectAttempts));
        if (!_isTranslating || _isStopping) return;

        final apiKey = await settingsRepository.getApiKey();
        if (apiKey == null || apiKey.isEmpty) break;
        final targetLanguage = await settingsRepository.getTargetLanguage();
        _connectInProgress = true;
        try {
          await translationService.connect(
            apiKey: apiKey.trim(),
            targetLanguage: targetLanguage,
            voice: await settingsRepository.getVoice(),
            enableSourceTranscription: _enableSourceTranscription,
            newSession: false,
            sourceLanguage: await _sourceLanguageHint(),
            glossary: await _buildGlossary(targetLanguage),
            speechEnabled: _speechEnabled && _ttsEngine == 'soniox',
          );
          return; // a loss right after this continues the attempt count (see stableConnection)
        } catch (e) {
          AppLogger.error('Reconnect attempt $_reconnectAttempts failed: $e', tag: 'TranslationProvider');
        } finally {
          _connectInProgress = false;
        }
        if (!_isTranslating || _isStopping) return;
      }
    } finally {
      _reconnecting = false;
    }

    AppLogger.error('Giving up after $_reconnectAttempts reconnect attempts', tag: 'TranslationProvider');
    _status = TranslationStatus.disconnected;
    await stopTranslation();
  }

  /// Region of the API key's Soniox project: stored after the check on saving the key;
  /// detected here for keys saved before region support. Null = key rejected everywhere.
  Future<SonioxRegion?> _resolveRegion(String apiKey) async {
    final stored = SonioxRegion.fromCode(await settingsRepository.getSonioxRegion());
    if (stored != null) return stored;
    _status = TranslationStatus.checkingKey;
    notifyListeners();
    final check = await regionDetector.detect(apiKey);
    if (check == SonioxKeyCheck.invalid) {
      _status = TranslationStatus.keyRejected;
      notifyListeners();
      return null;
    }
    final region = check.region;
    if (region != null) await settingsRepository.setSonioxRegion(region.code);
    return region ?? SonioxRegion.eu; // unknown (offline): try EU, the connection reports errors
  }

  Future<void> startTranslation() async {
    _reconnectAttempts = 0;
    _connectedAt = null;
    _liveSince = null;
    _isStopping = false;

    final apiKey = await settingsRepository.getApiKey();
    if (apiKey == null || apiKey.trim().isEmpty) {
      _status = TranslationStatus.noApiKey;
      AppLogger.warning('Start translation failed: API key missing', tag: 'TranslationProvider');
      notifyListeners();
      return;
    }

    final region = await _resolveRegion(apiKey.trim());
    if (region == null) return; // invalid key, message already set

    final targetLanguage = await settingsRepository.getTargetLanguage();
    final voice = await settingsRepository.getVoice();
    _ttsEngine = await settingsRepository.getTtsEngine();
    _enableSourceTranscription =
        await settingsRepository.getEnableSourceTranscription();
    _speechEnabled = await settingsRepository.getSpeechEnabled();
    playoutScheduler.outputGain = await settingsRepository.getOutputGain();
    final voiceProcessingMode = await settingsRepository.getVoiceProcessingMode();
    final headphones = await AndroidPlatform.isHeadphoneConnected();
    audioService.voiceProcessing = switch (voiceProcessingMode) {
      'on' => true,
      'off' => false,
      _ => !headphones,
    };

    AppLogger.info(
      'Start translation (lang=$targetLanguage, speech=$_speechEnabled, voice=$voice, ttsEngine=$_ttsEngine, gain=${playoutScheduler.outputGain}x, voiceProcessing=${audioService.voiceProcessing} (mode $voiceProcessingMode, headphones=$headphones))',
      tag: 'TranslationProvider',
    );

    if (_ttsEngine == 'onboard') {
      await onboardTtsService.setLanguage(targetLanguage);
    }

    // Ask for the microphone before anything else: Android 14+ refuses (and crashes the app on)
    // a foreground service of type microphone while RECORD_AUDIO is not granted.
    if (!await audioService.checkAndRequestPermissions()) {
      AppLogger.warning('Microphone permission denied', tag: 'TranslationProvider');
      _status = TranslationStatus.micPermissionDenied;
      notifyListeners();
      return;
    }

    _targetTranscript.clear();
    _sourceTranscript.clear();
    _sentenceBuffer = '';
    playoutScheduler.reset();
    _isTranslating = true;
    _status = TranslationStatus.initializing;
    notifyListeners();

    try {
      await _enableWakeLock(true);
      await audioService.prepareAudioForPlayback();
      await playoutScheduler.start();

      // Start network connection
      _connectInProgress = true;
      await translationService.connect(
        apiKey: apiKey.trim(),
        targetLanguage: targetLanguage,
        voice: voice,
        enableSourceTranscription: _enableSourceTranscription,
        sourceLanguage: await _sourceLanguageHint(),
        glossary: await _buildGlossary(targetLanguage),
        region: region,
        // Soniox TTS only while reading aloud (the onboard engine speaks locally).
        speechEnabled: _speechEnabled && _ttsEngine == 'soniox',
      );
      _connectInProgress = false;

      // Start audio recording and stream chunks to network continuously.
      // The foreground service keeps the mic alive with the screen off / app in background.
      if (AndroidPlatform.isAndroid) {
        // Android 13+: the service notification needs this permission (service runs either way).
        await Permission.notification.request();
      }
      await AndroidPlatform.startForegroundService();
      unawaited(_logForegroundServiceStart());
      await audioService.startRecording();
      _micRecorder = await _openMicRecorderIfEnabled();
      _audioRecordSubscription = audioService.audioStream.listen((chunk) {
        translationService.sendAudioChunk(chunk);
        _micRecorder?.add(chunk);
      });
      _statsTimer?.cancel();
      _statsTimer = Timer.periodic(statsLogInterval, (_) => _logStats());
    } catch (e) {
      _connectInProgress = false;
      _status = TranslationStatus.startFailed;
      _statusError = e.toString();
      _isTranslating = false;
      await AndroidPlatform.stopForegroundService();
      await _enableWakeLock(false);
      notifyListeners();
    }
  }

  /// Switches reading aloud on or off (saved). While translating, switching on first speaks the
  /// last translated sentence (plus the sentence in progress), then continues live; switching
  /// off silences playback at once and closes the TTS connection.
  Future<void> setSpeechEnabled(bool enabled) async {
    if (enabled == _speechEnabled) return;
    _speechEnabled = enabled;
    notifyListeners();
    await settingsRepository.setSpeechEnabled(enabled);
    if (!_isTranslating || _isStopping) return;

    final resume = enabled ? speechResumeText(_targetTranscript.finalText) : '';
    AppLogger.info('Reading aloud ${enabled ? 'on' : 'off'} while live (resume ${resume.length} chars)',
        tag: 'TranslationProvider');
    if (_ttsEngine == 'onboard') {
      _sentenceInactivityTimer?.cancel();
      _sentenceBuffer = '';
      if (enabled) {
        _sentenceBuffer = resume;
        _restartSentenceInactivityTimer();
        _processSentenceBuffer(force: false);
      } else {
        await onboardTtsService.stop();
      }
      return;
    }
    if (!enabled) await playoutScheduler.clear();
    await translationService.setSpeechEnabled(enabled, resumeText: resume);
  }

  Future<void> stopTranslation() async {
    _isStopping = true;
    _status = TranslationStatus.stopping;
    notifyListeners();

    _sentenceInactivityTimer?.cancel();
    _sentenceInactivityTimer = null;
    if (_statsTimer != null) {
      _statsTimer!.cancel();
      _statsTimer = null;
      _logStats(); // final totals, before playout is reset
    }

    playoutScheduler.flushPreRoll();

    await _audioRecordSubscription?.cancel();
    _audioRecordSubscription = null;
    final recorder = _micRecorder;
    _micRecorder = null;
    await recorder?.close();

    await audioService.stopRecording();
    await AndroidPlatform.stopForegroundService();
    await translationService.gracefulStop();
    await playoutScheduler.stop();

    if (_ttsEngine == 'onboard') {
      _processSentenceBuffer(force: true);
      await onboardTtsService.drainQueue(timeout: const Duration(seconds: 8));
      await onboardTtsService.stop();
    }

    await _enableWakeLock(false);

    _isTranslating = false;
    notifyListeners();
  }

  Future<void> _enableWakeLock(bool enable) async {
    try {
      if (enable) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (e) {
      // Ignore Wakelock errors on unsupported platforms
    }
  }

  /// Opens a WAV writer for the mic audio sent to STT (debug setting); keeps only the latest file.
  Future<WavFileWriter?> _openMicRecorderIfEnabled() async {
    if (kIsWeb || !await settingsRepository.getMicRecording()) return null;
    try {
      final dir = await getApplicationDocumentsDirectory();
      await for (final entity in dir.list()) {
        if (entity is File && entity.uri.pathSegments.last.startsWith(WavFileWriter.filePrefix)) {
          await entity.delete();
        }
      }
      final ts = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
      return await WavFileWriter.open('${dir.path}/${WavFileWriter.filePrefix}$ts.wav',
          sampleRate: AudioService.inputSampleRate);
    } catch (e) {
      AppLogger.warning('Mic recording could not be started: $e', tag: 'TranslationProvider');
      return null;
    }
  }

  /// Preset glossary (if one is selected) combined with the free-text glossary; free-text entries win.
  Future<Glossary> _buildGlossary(String targetLanguage) async {
    var glossary = const Glossary();
    final asset = SettingsRepository.glossaryPresetAssets[await settingsRepository.getGlossaryPreset()];
    if (asset != null) {
      try {
        final raw = await rootBundle.loadString(asset);
        glossary = Glossary.parse(raw, targetLanguage: targetLanguage);
      } catch (e) {
        AppLogger.warning('Glossary preset could not be loaded: $e', tag: 'TranslationProvider');
      }
    }
    final user = Glossary.parse(await settingsRepository.getGlossary(), targetLanguage: targetLanguage);
    return glossary.merge(user);
  }

  Future<String?> _sourceLanguageHint() async {
    final code = await settingsRepository.getSourceLanguage();
    return code.isEmpty ? null : code;
  }

  void clearTranscript() {
    _targetTranscript.clear();
    _sourceTranscript.clear();
    _sentenceInactivityTimer?.cancel();
    _sentenceInactivityTimer = null;
    _sentenceBuffer = '';
    onboardTtsService.stop();
    notifyListeners();
  }

  @override
  void dispose() {
    _sentenceInactivityTimer?.cancel();
    _audioRecordSubscription?.cancel();
    _audioPlaybackSubscription?.cancel();
    _transcriptSubscription?.cancel();
    _transcriptUpdateSubscription?.cancel();
    _networkStateSubscription?.cancel();
    _audioLevelSubscription?.cancel();
    _bufferStatusSubscription?.cancel();
    _speechReconnectingSubscription?.cancel();
    _statsTimer?.cancel();
    playoutScheduler.dispose();
    onboardTtsService.stop();
    _enableWakeLock(false);
    super.dispose();
  }
}

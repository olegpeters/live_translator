import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../audio/playout_scheduler.dart' show SegmentBoundary;
import '../logging/app_logger.dart';
import '../translation/glossary.dart';
import '../translation/translation_segmenter.dart';
import '../translation/tts_stream_manager.dart';
import 'soniox_region.dart';

export 'soniox_region.dart' show SonioxRegion, WebSocketChannelFactory;

enum TranslationConnectionState {
  disconnected,
  connecting,
  connected,
  closing,
  closed,
  error,
}


/// A chunk of translated PCM16 mono audio together with its sample rate and sequence tracking.
class AudioDelta {
  static const int defaultSampleRate = 24000;

  final Uint8List bytes;
  final int sampleRate;
  final int sequenceNumber;
  final String streamId;
  final double? measuredLatencySeconds;
  final bool isLastInStream;

  /// Segment boundary type (set on the last chunk / end marker of a stream).
  final SegmentBoundary? boundary;

  const AudioDelta(
    this.bytes, {
    this.sampleRate = defaultSampleRate,
    this.sequenceNumber = 0,
    this.streamId = '',
    this.measuredLatencySeconds,
    this.isLastInStream = false,
    this.boundary,
  });
}

/// Incremental transcript update from one STT response.
///
/// Soniox sends final tokens exactly once; non-final tokens are re-sent with every response
/// and replace the previous provisional text.
class TranscriptUpdate {
  final bool isSource;
  final String finalText;
  final String provisionalText;

  const TranscriptUpdate({
    required this.isSource,
    required this.finalText,
    required this.provisionalText,
  });
}

class SonioxRealtimeTranslationService {
  /// 50 ms of 24 kHz PCM16 mono audio (24000 * 0.05 * 2 bytes) for low latency.
  static const int frameBytes = 2400;
  /// Mic audio kept while the STT connection is down (10 s of 24 kHz PCM16 mono); older audio
  /// is discarded.
  static const int maxPendingInputAudioBytes = 480000;

  /// Buffered mic audio above this (0.5 s) is not sent in one burst but paced, see [_drainTick].
  static const int pacedBacklogBytes = 24000;

  /// Pacing of buffered mic audio after a reconnect: 3 frames (150 ms of audio) every 100 ms,
  /// i.e. 1.5x real time. Soniox asks for "real-time or near real-time" cadence and may
  /// disconnect on prolonged bursts.
  static const Duration drainInterval = Duration(milliseconds: 100);
  static const int drainFramesPerTick = 3;
  /// Mic frames (50 ms each) whose level is logged once per connection: shows a silent mic.
  static const int _levelLoggedFramesLimit = 20;

  /// TTS connection is closed by Soniox after ~40s without any message; keepalive every 20s.
  static const Duration ttsKeepAliveInterval = Duration(seconds: 20);

  /// Gap between consecutive final source tokens that is logged as possible lost speech.
  static const int sttGapLogThresholdMs = 2500;

  final Duration readyTimeout;
  final WebSocketChannelFactory? channelFactory;

  WebSocketChannel? _sttChannel;
  WebSocketChannel? _ttsChannel;
  StreamSubscription? _sttSubscription;
  StreamSubscription? _ttsSubscription;
  Timer? _stopTimer;

  final BytesBuilder _pending = BytesBuilder();
  Timer? _drainTimer;
  int _levelLoggedFrames = 0;
  double _levelSumSquares = 0;

  // --- session totals for [statsSummary]
  int _sentFrames = 0;
  int _discardedInputBytes = 0;
  int _sttConnections = 0;
  int _ttsReconnects = 0;
  int _translatedChars = 0;
  bool _bufferingLogged = false;
  bool _overflowLogged = false;

  // --- STT responses (session totals / current connection), to see whether Soniox answers at all
  int _sttResponses = 0;
  int _sttResponsesIgnored = 0;
  int _finalOriginal = 0, _finalTranslated = 0, _finalUntranslated = 0;
  int _connectionResponses = 0;
  int _connectionFramesSent = 0;
  int? _serverAudioMs;
  bool _silentSttWarned = false;

  /// Audio sent on one connection without any STT response before a warning (10 s).
  static const int silentSttWarningFrames = 200;
  bool _ttsDeferLogged = false;

  Completer<void>? _readyCompleter;
  bool _isReady = false;

  Stopwatch? _connectWatch;
  String _apiKey = '';
  SonioxRegion _region = SonioxRegion.eu;
  String _targetLanguage = 'ru';
  String _voice = 'Daniel';
  bool _enableSourceTranscription = false;
  String? _sourceLanguage;
  Glossary _glossary = const Glossary();
  bool _speechEnabled = true;
  int _ignoredTokens = 0;
  Timer? _keepAliveTimer;
  int _ttsReconnectAttempts = 0;

  /// A lost TTS connection is replaced (session live, reading aloud on, not stopping).
  bool _ttsKeepAlive = false;
  bool _speechReconnecting = false;

  /// Set by the owner of the playout: discards the audio received so far for a TTS stream if
  /// none of it was played yet (true), so the sentence can be synthesized again as a whole.
  bool Function(String streamId)? discardUnplayedAudio;
  /// Changes whenever the TTS connection is opened or closed on purpose; a reconnect loop
  /// started before that gives up.
  int _ttsGeneration = 0;

  /// Generation a reconnect loop is running for (null: none).
  int? _ttsReconnectingFor;
  final math.Random _random = math.Random();

  late final TtsStreamManager _tts = TtsStreamManager(
    send: _sendTts,
    configFor: _ttsConfig,
    onAudio: _onTtsAudio,
    log: _log,
    discardUnplayed: (id) => discardUnplayedAudio?.call(id) ?? false,
    onStalled: _onTtsStalled,
  );
  late final TranslationSegmenter _segmenter = TranslationSegmenter(onPiece: _tts.sendPiece);
  DateTime? _lastInputAudioSentTime;
  double _translationLatencySeconds = 0.0;

  final _audioDeltaController = StreamController<AudioDelta>.broadcast();
  final _transcriptDeltaController = StreamController<String>.broadcast();
  final _sourceTranscriptController = StreamController<String>.broadcast();
  final _transcriptUpdateController = StreamController<TranscriptUpdate>.broadcast();
  int? _lastFinalSourceEndMs;
  final _stateController =
      StreamController<TranslationConnectionState>.broadcast();
  final _speechReconnectingController = StreamController<bool>.broadcast();

  TranslationConnectionState _currentState =
      TranslationConnectionState.disconnected;

  Stream<AudioDelta> get onAudioDelta => _audioDeltaController.stream;
  Stream<String> get onTranscriptDelta => _transcriptDeltaController.stream;
  Stream<String> get onSourceTranscriptDelta =>
      _sourceTranscriptController.stream;
  /// Final + provisional transcript updates (source and target), one event per kind and STT response.
  Stream<TranscriptUpdate> get onTranscriptUpdate => _transcriptUpdateController.stream;
  Stream<TranslationConnectionState> get onStateChanged =>
      _stateController.stream;

  /// True while a lost TTS connection is being replaced (translation text continues).
  Stream<bool> get onSpeechReconnectingChanged => _speechReconnectingController.stream;
  bool get speechReconnecting => _speechReconnecting;

  /// Totals of the current session, for the periodic session statistics in the log.
  String get statsSummary =>
      'mic ${(_sentFrames * 0.05).toStringAsFixed(0)}s sent'
      '${_discardedInputBytes > 0 ? ' (${(_discardedInputBytes / 48000).toStringAsFixed(1)}s lost in outages)' : ''}, '
      'STT $_sttResponses responses'
      '${_sttResponsesIgnored > 0 ? ' ($_sttResponsesIgnored ignored, not live)' : ''}'
      '${_serverAudioMs != null ? ', server processed ${(_serverAudioMs! / 1000).toStringAsFixed(0)}s audio' : ''}, '
      'final tokens $_finalOriginal original / $_finalTranslated translated / $_finalUntranslated untranslated, '
      '$_translatedChars chars translated, translation latency ${_translationLatencySeconds.toStringAsFixed(2)}s, '
      'STT connections $_sttConnections, TTS reconnects $_ttsReconnects';

  TranslationConnectionState get currentState => _currentState;
  bool get isReady => _isReady;
  bool get enableSourceTranscription => _enableSourceTranscription;
  double get translationLatencySeconds => _translationLatencySeconds;

  SonioxRealtimeTranslationService({
    this.channelFactory,
    this.readyTimeout = const Duration(seconds: 8),
  });

  void _log(String message, {Object? error, StackTrace? stackTrace, bool warning = false}) {
    developer.log(
      message,
      name: 'SonioxRealtimeTranslationService',
      error: error,
      stackTrace: stackTrace,
    );
    AppLogger.log(
      message,
      tag: 'SonioxService',
      level: error != null
          ? LogLevel.error
          : warning
              ? LogLevel.warning
              : LogLevel.info,
      error: error,
      stackTrace: stackTrace,
    );
  }

  void _setSpeechReconnecting(bool value) {
    if (value == _speechReconnecting) return;
    _speechReconnecting = value;
    if (!_speechReconnectingController.isClosed) _speechReconnectingController.add(value);
  }

  void _setState(TranslationConnectionState state) {
    if (state != _currentState) _log('State: ${_currentState.name} -> ${state.name}');
    _currentState = state;
    if (!_stateController.isClosed) {
      _stateController.add(state);
    }
  }

  Future<void> connect({
    required String apiKey,
    required String targetLanguage,
    String voice = 'Daniel',
    bool enableSourceTranscription = false,
    bool newSession = true,
    String? sourceLanguage,
    Glossary glossary = const Glossary(),
    /// Region of the API key's Soniox project; null keeps the previous one (reconnects).
    SonioxRegion? region,
    /// Read the translation aloud (TTS connection); without it only text is produced.
    bool speechEnabled = true,
  }) async {
    if (_currentState == TranslationConnectionState.connecting) {
      _log('Connect already in progress; waiting for ready');
      await _readyCompleter?.future;
      return;
    }
    if (_currentState == TranslationConnectionState.connected) {
      _log('Connect skipped: already in state $_currentState');
      return;
    }

    _apiKey = apiKey;
    if (region != null) _region = region;
    _targetLanguage = targetLanguage;
    _voice = voice;
    _enableSourceTranscription = enableSourceTranscription;
    _sourceLanguage = sourceLanguage;
    _glossary = glossary;
    _speechEnabled = speechEnabled;
    final readyCompleter = Completer<void>();
    _readyCompleter = readyCompleter;
    readyCompleter.future.ignore(); // failures surface through the channels' ready futures
    _setState(TranslationConnectionState.connecting);

    await _closeStt(); // leftover of a lost connection
    if (newSession) {
      // Stream indices stay monotonic across reconnects within a session:
      // the playout scheduler drops audio of segments it has already finished.
      await _closeTts();
      _tts.resetSession();
      _segmenter.reset();
      _pending.clear();
      _sentFrames = 0;
      _discardedInputBytes = 0;
      _sttConnections = 0;
      _ttsReconnects = 0;
      _translatedChars = 0;
      _ignoredTokens = 0;
      _sttResponses = 0;
      _sttResponsesIgnored = 0;
      _finalOriginal = 0;
      _finalTranslated = 0;
      _finalUntranslated = 0;
    } else {
      _log('Reconnecting within session (next TTS stream index ${_tts.nextStreamIndex}, '
          '${_pending.length} bytes mic audio pending, TTS connection '
          '${_ttsChannel != null ? 'kept' : _ttsReconnectingFor == _ttsGeneration ? 'reconnecting' : 'new'})');
    }
    if (!_speechEnabled) await _closeTts();
    _ttsKeepAlive = _speechEnabled;
    _lastFinalSourceEndMs = null; // STT audio timeline restarts with every connection
    _lastInputAudioSentTime = null;
    _translationLatencySeconds = 0.0;
    _isReady = false;
    _levelLoggedFrames = 0;
    _levelSumSquares = 0;
    _connectionResponses = 0;
    _connectionFramesSent = 0;
    _serverAudioMs = null;
    _silentSttWarned = false;
    _connectWatch = Stopwatch()..start();
    _log('Connecting to Soniox STT & TTS WebSockets (region ${_region.code})...');

    try {
      // 1. STT + translation
      final stt = openSonioxChannel(Uri.parse(_region.sttUrl), apiKey, factory: channelFactory);
      _sttChannel = stt;
      _sttSubscription = stt.stream.listen(
        (data) => _handleSttMessage(data),
        onError: (error, stackTrace) {
          _log('STT WebSocket error: $error', error: error, stackTrace: stackTrace);
          _failReady(error, stackTrace);
          _onSttLost(stt, TranslationConnectionState.error);
        },
        onDone: () {
          if (!identical(_sttChannel, stt)) return;
          final expected = _currentState == TranslationConnectionState.closing;
          _log('STT WebSocket closed (code: ${stt.closeCode})', warning: !expected);
          if (expected) {
            close(); // graceful stop finished
            return;
          }
          if (!_isReady) {
            _failReady(StateError('STT WebSocket closed before session was ready'));
          }
          _onSttLost(stt, TranslationConnectionState.closed);
        },
      );

      // 2. TTS: independent of the STT connection. A TTS connection that survived an STT
      // reconnect is kept with its running streams; a lost one is replaced by its own loop.
      WebSocketChannel? newTts;
      if (_speechEnabled && _ttsChannel == null && _ttsReconnectingFor != _ttsGeneration) {
        _ttsGeneration++;
        _ttsReconnectAttempts = 0;
        newTts = openSonioxChannel(Uri.parse(_region.ttsUrl), apiKey, factory: channelFactory);
        _ttsChannel = newTts;
        _listenTts();
        if (!newSession) {
          // New TTS connection: re-send streams that had not produced audio yet.
          _tts.onConnectionReset();
        }
      }

      // Send initial STT configuration (queued until the socket is open)
      _sendSttConfig();

      // The session only counts as connected once the handshakes went through; otherwise a
      // connection that never comes up would look like a successful (re)connect. On a reconnect
      // a failing TTS handshake is left to the TTS reconnect loop.
      await Future.wait([stt.ready, if (newTts != null && newSession) newTts.ready])
          .timeout(readyTimeout, onTimeout: () {
        throw TimeoutException('Soniox session failed to connect within ${readyTimeout.inSeconds} s', readyTimeout);
      });
      if (!identical(_readyCompleter, readyCompleter)) {
        throw StateError('Soniox connection closed while connecting');
      }
      _markReady();
    } catch (e, stackTrace) {
      _log('Failed to establish Soniox translation session: $e',
          error: e, stackTrace: stackTrace);
      if (newSession) {
        await close();
      } else {
        await _closeStt(); // the TTS connection and its streams stay
      }
      _setState(TranslationConnectionState.error);
      rethrow;
    }
  }

  /// The STT connection was lost: only it is torn down. The TTS connection keeps delivering
  /// the sentences already sent; the owner reconnects with `connect(newSession: false)`.
  void _onSttLost(WebSocketChannel channel, TranslationConnectionState state) {
    if (!identical(_sttChannel, channel)) return;
    unawaited(_closeStt());
    _setState(state);
  }

  Future<void> _closeStt() async {
    _drainTimer?.cancel();
    _drainTimer = null;
    _isReady = false;
    final sub = _sttSubscription;
    final channel = _sttChannel;
    _sttSubscription = null;
    _sttChannel = null;
    await sub?.cancel();
    unawaited(channel?.sink.close().catchError((_) {}));
  }

  Future<void> _closeTts() async {
    _ttsGeneration++; // stops a reconnect loop
    _setSpeechReconnecting(false);
    final sub = _ttsSubscription;
    final channel = _ttsChannel;
    _ttsSubscription = null;
    _ttsChannel = null;
    await sub?.cancel();
    unawaited(channel?.sink.close().catchError((_) {}));
  }

  void _sendSttConfig() {
    // Authentication happens via Authorization header / WebSocket protocol only;
    // 'api_key' in the config is deprecated and must not be sent in addition.
    final config = {
      'model': 'stt-rt-v6',
      'audio_format': 'pcm_s16le',
      'sample_rate': 24000,
      'num_channels': 1,
      'enable_endpoint_detection': true,
      // Expected spoken language: improves recognition and keeps the target-language echo of
      // our own playback (speaker mode) from being treated as source speech.
      if (_sourceLanguage != null) 'language_hints': [_sourceLanguage],
      if (_glossary.toSonioxContext() != null) 'context': _glossary.toSonioxContext(),
      'translation': {
        'type': 'one_way',
        'target_language': _targetLanguage,
      },
    };
    _log('Sending STT config (source: ${_sourceLanguage ?? 'auto'}, target: $_targetLanguage, '
        'glossary: ${_glossary.terms.length} terms / ${_glossary.translationTerms.length} translations, '
        '~${_glossary.estimatedTokens} tokens)');
    if (_glossary.estimatedTokens > 7000) {
      _log('Glossary context is close to the Soniox limit of 8000 tokens', warning: true);
    }
    _sttChannel?.sink.add(jsonEncode(config));
  }

  Map<String, dynamic> _ttsConfig(String streamId) {
    return {
      'stream_id': streamId,
      'model': 'tts-rt-v2',
      'language': _targetLanguage,
      'voice': _voice,
      'audio_format': 'pcm_s16le',
      'sample_rate': 24000,
    };
  }

  void _sendTts(Map<String, dynamic> message) {
    final channel = _ttsChannel;
    if (channel == null) {
      // Streams without audio are re-sent by TtsStreamManager.onConnectionReset().
      if (!_ttsDeferLogged) {
        _ttsDeferLogged = true; // once per outage, not per message
        _log('TTS channel unavailable; text is kept and sent after the reconnect', warning: true);
      }
      return;
    }
    _ttsDeferLogged = false;
    channel.sink.add(jsonEncode(message));
  }

  void _onTtsAudio(TtsAudioEvent event) {
    if (_audioDeltaController.isClosed) return;
    _audioDeltaController.add(AudioDelta(
      event.bytes,
      sampleRate: 24000,
      sequenceNumber: event.sequenceNumber,
      streamId: event.streamId,
      measuredLatencySeconds: event.latencySeconds,
      isLastInStream: event.isLast,
      boundary: event.boundary,
    ));
  }

  void _listenTts() {
    final channel = _ttsChannel!;
    _ttsSubscription = channel.stream.listen(
      (data) => _handleTtsMessage(data),
      onError: (error, stackTrace) {
        _log('TTS WebSocket error: $error', error: error, stackTrace: stackTrace);
        if (identical(_ttsChannel, channel)) _reconnectTtsChannel();
      },
      onDone: () {
        if (!identical(_ttsChannel, channel)) return;
        _log('TTS WebSocket closed (code: ${channel.closeCode})', warning: _ttsWanted);
        _reconnectTtsChannel();
      },
    );
  }

  void _startKeepAliveTimer() {
    _keepAliveTimer?.cancel();
    // Soniox TTS closes the connection after ~40s without any client message (e.g. long pauses
    // between utterances). Keepalives don't extend per-stream text timeouts, so they're always safe.
    _keepAliveTimer = Timer.periodic(ttsKeepAliveInterval, (_) {
      _ttsChannel?.sink.add(jsonEncode({'keep_alive': true}));
    });
  }

  /// Delay before TTS reconnect [attempt] (1-based): 0.3 s doubling up to 5 s, ±20 % jitter.
  static Duration ttsReconnectDelay(int attempt, {double jitter = 0.5}) {
    final baseMs = math.min(5000, 300 * math.pow(2, math.min(attempt - 1, 10))).toDouble();
    return Duration(milliseconds: (baseMs * (0.8 + 0.4 * jitter)).round());
  }

  bool get _ttsWanted => _speechEnabled && _ttsKeepAlive && _apiKey.isNotEmpty;

  /// Text was sent but the TTS connection delivers nothing (see [TtsStreamManager.stallTimeout]):
  /// treat it as dead and replace it. Also covers the web, where there is no ping.
  void _onTtsStalled() {
    _log('TTS connection stalled; replacing it', warning: true);
    _reconnectTtsChannel();
  }

  /// Replaces a lost TTS connection. Keeps trying (with backoff) as long as the session is live
  /// and reading aloud is on; the attempt counter restarts once the new connection delivers.
  Future<void> _reconnectTtsChannel() async {
    if (_ttsReconnectingFor == _ttsGeneration || !_ttsWanted) return;
    final generation = _ttsGeneration;
    _ttsReconnectingFor = generation;
    _ttsReconnects++;
    _setSpeechReconnecting(true);
    bool current() => generation == _ttsGeneration && _ttsWanted;
    try {
      final oldSub = _ttsSubscription;
      final oldChannel = _ttsChannel;
      _ttsSubscription = null;
      _ttsChannel = null;
      await oldSub?.cancel();
      unawaited(oldChannel?.sink.close().catchError((_) {}));

      while (current()) {
        _ttsReconnectAttempts++;
        final delay = ttsReconnectDelay(_ttsReconnectAttempts, jitter: _random.nextDouble());
        final attempt = _ttsReconnectAttempts;
        await Future<void>.delayed(delay);
        if (!current()) return;

        final channel = openSonioxChannel(Uri.parse(_region.ttsUrl), _apiKey, factory: channelFactory);
        try {
          await channel.ready.timeout(readyTimeout);
        } catch (e) {
          // The first failures and then every 10th: a long outage must not flood the log.
          if (attempt <= 3 || attempt % 10 == 0) {
            _log('TTS reconnect attempt $attempt failed: $e', warning: true);
          }
          unawaited(channel.sink.close().catchError((_) {}));
          continue;
        }
        if (!current()) {
          unawaited(channel.sink.close().catchError((_) {}));
          return;
        }
        _ttsChannel = channel;
        _listenTts();
        _log('TTS WebSocket reconnected (attempt $attempt)');
        _setSpeechReconnecting(false);
        _tts.onConnectionReset();
        return;
      }
    } finally {
      if (_ttsReconnectingFor == generation) {
        _ttsReconnectingFor = null;
        _setSpeechReconnecting(false);
      }
    }
  }

  void _markReady() {
    if (_isReady) return;
    _isReady = true;
    _startKeepAliveTimer();
    _sttConnections++;
    _bufferingLogged = false;
    _overflowLogged = false;
    _log('Soniox session ready after ${_connectWatch?.elapsedMilliseconds} ms');
    _setState(TranslationConnectionState.connected);
    _sendPending();
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _failReady(Object error, [StackTrace? stackTrace]) {
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }

  void _handleSttMessage(dynamic message) {
    if (_currentState == TranslationConnectionState.disconnected ||
        _currentState == TranslationConnectionState.closed) {
      _sttResponsesIgnored++;
      return;
    }
    _sttResponses++;
    _connectionResponses++;
    try {
      if (message is! String) {
        _log('Unexpected binary STT message (${message.runtimeType}); ignored', warning: true);
        return;
      }
      final Map<String, dynamic> response = jsonDecode(message);
      final processed = (response['total_audio_proc_ms'] as num?)?.toInt();
      if (processed != null) _serverAudioMs = processed;

      if (response.containsKey('error_code') && response['error_code'] != null) {
        _log('Soniox STT Error: ${response['error_code']} - ${response['error_message']}', warning: true);
        _failReady(StateError('Soniox error: ${response['error_message']}'));
        final channel = _sttChannel;
        if (channel != null) {
          _onSttLost(channel, TranslationConnectionState.error);
        } else {
          _setState(TranslationConnectionState.error);
        }
        return;
      }

      final List<dynamic>? tokens = response['tokens'] as List<dynamic>?;
      if (tokens != null) {
        _handleSttTokens(tokens);
      }
    } catch (e, stackTrace) {
      _log('Error handling STT message: $e', error: e, stackTrace: stackTrace);
    }
  }

  void _handleSttTokens(List<dynamic> tokens) {
    final finalSource = StringBuffer();
    final provisionalSource = StringBuffer();
    final finalTarget = StringBuffer();
    final provisionalTarget = StringBuffer();

    for (final tokenObj in tokens) {
      if (tokenObj is! Map<String, dynamic>) continue;
      final String text = tokenObj['text'] as String? ?? '';
      final String translationStatus = tokenObj['translation_status'] as String? ?? '';
      final bool isFinal = tokenObj['is_final'] as bool? ?? tokenObj['final'] as bool? ?? true;

      if (text == '<end>') {
        if (_speechEnabled) _segmenter.endOfUtterance();
        continue;
      }
      if (text.isEmpty) continue;

      if (translationStatus == 'original') {
        // Original-language text is intentionally not logged (only timing for gap diagnostics).
        if (isFinal) {
          _finalOriginal++;
          finalSource.write(text);
          _trackSourceTiming(tokenObj);
        } else {
          provisionalSource.write(text);
        }
      } else if (translationStatus == 'none') {
        // Spoken text not translated, typically already in the target language
        // (e.g. echo of our own TTS output in speaker mode).
        if (isFinal) _finalUntranslated++;
        if (isFinal && ++_ignoredTokens % 20 == 1) {
          _log('STT: $_ignoredTokens final token(s) with translation_status "none" ignored '
              '(target-language speech / possible playback echo)');
        }
      } else if (translationStatus == 'translation') {
        if (isFinal) {
          // Not logged per token (hundreds per minute, and the log must hold no translations);
          // the TTS stream summary and the session statistics cover it.
          _translatedChars += text.length;
          _finalTranslated++;
          if (_lastInputAudioSentTime != null) {
            _translationLatencySeconds =
                DateTime.now().difference(_lastInputAudioSentTime!).inMilliseconds / 1000.0;
          }
          finalTarget.write(text);
          if (_speechEnabled) _segmenter.addToken(text);
        } else {
          provisionalTarget.write(text);
        }
      }
    }

    void emit(bool isSource, StringBuffer fin, StringBuffer prov,
        StreamController<String> deltaController) {
      final f = fin.toString();
      if (f.isNotEmpty && !deltaController.isClosed) {
        deltaController.add(f);
      }
      if (!_transcriptUpdateController.isClosed) {
        _transcriptUpdateController.add(TranscriptUpdate(
          isSource: isSource,
          finalText: f,
          provisionalText: prov.toString(),
        ));
      }
    }

    emit(true, finalSource, provisionalSource, _sourceTranscriptController);
    emit(false, finalTarget, provisionalTarget, _transcriptDeltaController);
  }

  /// Logs gaps between consecutive final source tokens (audio timeline of the STT session),
  /// to correlate lost speech with playback activity. Text itself is not logged.
  void _trackSourceTiming(Map<String, dynamic> token) {
    final startMs = (token['start_ms'] as num?)?.toInt();
    final endMs = (token['end_ms'] as num?)?.toInt();
    if (startMs == null || endMs == null) return;
    final lastEnd = _lastFinalSourceEndMs;
    if (lastEnd != null && startMs - lastEnd >= sttGapLogThresholdMs) {
      _log('STT source gap: no recognized words between audio ${(lastEnd / 1000).toStringAsFixed(1)}s '
          'and ${(startMs / 1000).toStringAsFixed(1)}s (${((startMs - lastEnd) / 1000).toStringAsFixed(1)}s)');
      // info: mostly the speaker pausing; only relevant when it coincides with playback
    }
    if (lastEnd == null || endMs > lastEnd) {
      _lastFinalSourceEndMs = endMs;
    }
  }

  void _handleTtsMessage(dynamic message) {
    // Independent of the STT connection state: sentences already sent keep playing while
    // the STT connection is being replaced.
    try {
      _ttsReconnectAttempts = 0; // the connection delivers
      if (message is String) {
        _tts.handleMessage(jsonDecode(message) as Map<String, dynamic>);
      } else if (message != null) {
        // Soniox TTS sends JSON with base64 audio and a stream_id. A raw binary frame carries no
        // stream_id, and guessing the stream would corrupt playout ordering -> drop it.
        _log('Unexpected binary TTS frame without stream_id; dropped', warning: true);
      }
    } catch (e, stackTrace) {
      _log('Error handling TTS message: $e', error: e, stackTrace: stackTrace);
    }
  }

  /// Sends raw PCM16 (24 kHz, mono) audio chunks to the STT WebSocket as binary frames.
  void sendAudioChunk(Uint8List pcm16Chunk) {
    if (pcm16Chunk.isEmpty) return;

    if (!_isReady ||
        _currentState != TranslationConnectionState.connected ||
        _sttChannel == null) {
      _pending.add(pcm16Chunk);
      if (_pending.length > maxPendingInputAudioBytes) {
        final all = _pending.takeBytes();
        final overflow = all.length - maxPendingInputAudioBytes;
        _pending.add(Uint8List.sublistView(all, overflow));
        if (!_overflowLogged) {
          _overflowLogged = true; // once per outage; the total is in the session statistics
          _log('STT channel not ready for more than ${maxPendingInputAudioBytes ~/ 48000}s; '
              'oldest mic audio is being discarded', warning: true);
        }
        _discardedInputBytes += overflow;
      } else if (!_bufferingLogged && _pending.length > pacedBacklogBytes) {
        _bufferingLogged = true; // once per outage, not per chunk
        _log('STT channel not ready; buffering mic audio (up to ${maxPendingInputAudioBytes ~/ 48000}s)');
      }
      return;
    }

    _pending.add(pcm16Chunk);
    _sendPending();
  }

  /// Sends the complete frames in [_pending]. A backlog (mic audio buffered while the STT
  /// connection was down) is not sent in one burst but paced by [_drainTick].
  void _sendPending() {
    if (_drainTimer != null) return; // the drain picks up what was just added
    if (_pending.length > pacedBacklogBytes) {
      _log('Sending ${(_pending.length / 48000).toStringAsFixed(1)}s of buffered mic audio paced at 1.5x real time');
      _drainTimer = Timer.periodic(drainInterval, (_) => _drainTick());
      _drainTick();
      return;
    }
    _sendFrames(_pending.length ~/ frameBytes);
  }

  void _drainTick() {
    if (!_isReady || _sttChannel == null) {
      _drainTimer?.cancel();
      _drainTimer = null;
      return;
    }
    _sendFrames(drainFramesPerTick);
    if (_pending.length < frameBytes) {
      _drainTimer?.cancel();
      _drainTimer = null;
      _log('Buffered mic audio sent; live again');
    }
  }

  /// Sends up to [maxFrames] complete frames from the front of [_pending].
  void _sendFrames(int maxFrames) {
    final count = math.min(maxFrames, _pending.length ~/ frameBytes);
    if (count <= 0) return;
    final Uint8List all = _pending.takeBytes();
    final sentBytes = count * frameBytes;
    for (var offset = 0; offset < sentBytes; offset += frameBytes) {
      _sendFrame(Uint8List.sublistView(all, offset, offset + frameBytes));
    }
    if (sentBytes < all.length) _pending.add(Uint8List.sublistView(all, sentBytes));
  }

  void _sendFrame(Uint8List frame) {
    _sttChannel?.sink.add(frame);
    _sentFrames++;
    _connectionFramesSent++;
    _lastInputAudioSentTime = DateTime.now();
    if (!_silentSttWarned && _connectionResponses == 0 && _connectionFramesSent >= silentSttWarningFrames) {
      _silentSttWarned = true; // once per connection
      _log('STT: no response at all after ${(_connectionFramesSent * 0.05).toStringAsFixed(0)}s of audio sent '
          '(state ${_currentState.name}, channel ${_sttChannel != null ? 'open' : 'missing'})', warning: true);
    }
    _logFirstFramesLevel(frame);
  }

  /// One line per connection with the level of the first second of mic audio (silent mic?).
  void _logFirstFramesLevel(Uint8List frame) {
    if (_levelLoggedFrames >= _levelLoggedFramesLimit) return;
    _levelLoggedFrames++;
    final data = ByteData.sublistView(frame);
    final sampleCount = frame.length ~/ 2;
    for (int i = 0; i < sampleCount; i++) {
      final s = data.getInt16(i * 2, Endian.little) / 32768.0;
      _levelSumSquares += s * s;
    }
    if (_levelLoggedFrames < _levelLoggedFramesLimit) return;
    final rms = math.sqrt(_levelSumSquares / (sampleCount * _levelLoggedFramesLimit));
    final dbfs = rms > 0 ? 20 * math.log(rms) / math.ln10 : double.negativeInfinity;
    _log('Mic level of the first second sent: ${dbfs.toStringAsFixed(1)} dBFS', warning: dbfs < -60);
  }

  /// Sends everything pending at once, the last frame padded with silence (stopping).
  void _flushPending() {
    _drainTimer?.cancel();
    _drainTimer = null;
    if (_pending.isEmpty || _sttChannel == null) {
      _pending.clear();
      return;
    }
    _sendFrames(_pending.length ~/ frameBytes);
    if (_pending.isEmpty) return;
    final Uint8List rest = _pending.takeBytes();
    final Uint8List frame = Uint8List(frameBytes);
    frame.setRange(0, rest.length, rest);
    _sendFrame(frame);
  }

  bool get speechEnabled => _speechEnabled;

  /// Switches reading aloud on or off during a session.
  ///
  /// Off: closes the TTS connection and forgets its streams (no further TTS cost).
  /// On: opens the TTS connection and speaks [resumeText] first (typically the last translated
  /// sentence plus the sentence in progress), then continues with new translations.
  Future<void> setSpeechEnabled(bool enabled, {String resumeText = ''}) async {
    if (enabled == _speechEnabled) return;
    _speechEnabled = enabled;
    _ttsGeneration++;
    _log('Reading aloud ${enabled ? 'on' : 'off'}');
    if (!enabled) {
      _ttsKeepAlive = false;
      _segmenter.reset();
      _tts.abandonAll();
      await _closeTts();
      return;
    }
    if (_currentState != TranslationConnectionState.connected) return; // next connect opens TTS
    _ttsKeepAlive = true;
    _ttsReconnectAttempts = 0;
    _setSpeechReconnecting(false);
    _segmenter.reset();
    _ttsChannel = openSonioxChannel(Uri.parse(_region.ttsUrl), _apiKey, factory: channelFactory);
    _listenTts();
    if (resumeText.trim().isNotEmpty) _segmenter.addToken(resumeText);
  }

  Future<void> gracefulStop() async {
    if (_currentState != TranslationConnectionState.connected) {
      await close();
      return;
    }

    _log('Initiating graceful stop...');
    _ttsKeepAlive = false; // a TTS connection lost now is not replaced
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _flushPending();
    _segmenter.flush(); // closes the open TTS stream with everything pending
    _isReady = false;
    _setState(TranslationConnectionState.closing);

    // Signal end of audio to STT WebSocket by sending empty frame
    _sttChannel?.sink.add('');

    _stopTimer?.cancel();
    _stopTimer = Timer(const Duration(seconds: 3), () {
      if (_currentState == TranslationConnectionState.closing) {
        _log('Graceful stop timeout; forcing close', warning: true);
        close();
      }
    });
  }

  Future<void> close() async {
    _log('Closing Soniox WebSocket connections...');
    _currentState = TranslationConnectionState.disconnected;
    _ttsKeepAlive = false;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    // TTS stream state, segmenter text and pending mic audio are kept so a reconnect continues
    // the session; connect(newSession: true) resets them.
    _lastInputAudioSentTime = null;
    _translationLatencySeconds = 0.0;
    _stopTimer?.cancel();
    _stopTimer = null;
    _isReady = false;
    final readyCompleter = _readyCompleter;
    _readyCompleter = null;
    if (readyCompleter != null && !readyCompleter.isCompleted) {
      readyCompleter.complete();
    }

    await _closeStt();
    await _closeTts();

    _setState(TranslationConnectionState.disconnected);
  }

  Future<void> dispose() async {
    await close();
    _segmenter.dispose();
    _tts.dispose();
    await _audioDeltaController.close();
    await _transcriptDeltaController.close();
    await _sourceTranscriptController.close();
    await _transcriptUpdateController.close();
    await _stateController.close();
    await _speechReconnectingController.close();
  }
}

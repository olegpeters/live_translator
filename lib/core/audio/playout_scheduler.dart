import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../logging/app_logger.dart';
import 'pcm_stream_player.dart';
import 'pcm_utils.dart';

/// How a TTS segment (stream) ends; controls the pause inserted after it.
enum SegmentBoundary {
  /// Sentence end (. ! ? …): natural longer pause.
  sentence,

  /// Clause end (, ; :): short pause.
  clause,

  /// Forced split without punctuation (e.g. idle timeout): minimal pause.
  soft,
}

/// A chunk of translated audio with sequence tracking for ordering.
class SequencedAudioDelta {
  final Uint8List bytes;
  final int sampleRate;

  /// `streamIndex * 1000000 + chunkIndex`, assigned on receipt (so chunks of a stream are
  /// always in order; only whole streams can overtake each other).
  final int sequenceNumber;
  final String streamId;
  final DateTime receivedAt;
  final bool isLastInStream;

  /// Boundary type of the segment; only meaningful on the last chunk / end marker.
  final SegmentBoundary? boundary;

  SequencedAudioDelta({
    required this.bytes,
    this.sampleRate = 24000,
    required this.sequenceNumber,
    required this.streamId,
    DateTime? receivedAt,
    this.isLastInStream = false,
    this.boundary,
  }) : receivedAt = receivedAt ?? clock.now();

  int get streamIndex => sequenceNumber ~/ 1000000;
  double get durationSeconds => bytes.length / (sampleRate * 2.0);
}

/// Playout health for the UI.
class AdaptiveBufferStatus {
  /// Predicted waiting time per segment needed to avoid mid-sentence starvation.
  final double targetDelaySeconds;

  /// Audio not yet played (scheduler queue + output device buffer).
  final double currentBufferDurationSeconds;
  final double currentPlaybackSpeed;

  /// Segments whose audio arrived after playout had already moved past them (audio dropped).
  final int lateSegmentsDropped;

  /// Waiting for the current segment to build up enough audio before it starts.
  final bool isPreRolling;
  final double ttsLatencySeconds;
  final bool hasRecentLateDrop;
  final int underruns;

  /// 1.0 = natural pauses, 0.0 = pauses removed (catch-up).
  final double pauseScale;

  const AdaptiveBufferStatus({
    required this.targetDelaySeconds,
    required this.currentBufferDurationSeconds,
    required this.currentPlaybackSpeed,
    required this.lateSegmentsDropped,
    required this.isPreRolling,
    this.ttsLatencySeconds = 0.0,
    this.hasRecentLateDrop = false,
    this.underruns = 0,
    this.pauseScale = 1.0,
  });
}

class _Segment {
  final String id;
  final int index;
  final List<SequencedAudioDelta> pending = [];

  /// Arrival time and audio seconds received before that chunk (for the need estimate).
  final List<(DateTime, double)> arrivals = [];
  bool ended = false;
  DateTime? firstArrival;

  /// Since when playout has been waiting for this segment with nothing to play.
  DateTime? blockedSince;
  double received = 0, emitted = 0;
  bool started = false;
  bool speechStarted = false;
  bool starving = false;

  /// The segment ran dry mid-speech: collect some audio before continuing.
  bool rebuffering = false;

  /// Arrival of the first audio after the segment ran dry.
  DateTime? rebufferSince;
  bool fadeInNext = false;

  // --- for the one log line written when the segment is finished
  /// When the segment became known (announcement = first text sent to TTS).
  final DateTime createdAt = clock.now();
  double textToAudible = 0, startWaited = 0, startBuffered = 0, startBacklog = 0;
  bool startComplete = false;
  double startSpeed = 1, startPauseScale = 1;
  double? need, targetBefore, targetAfter;
  int underruns = 0;
  Uint8List? heldSilence;
  SegmentBoundary boundary = SegmentBoundary.sentence;

  _Segment(this.id, this.index);

  double get pendingSeconds => pending.fold(0.0, (s, c) => s + c.durationSeconds);
}

/// Playout scheduler for streamed TTS audio ("talkspurt"-style jitter buffer).
///
/// - **Ordering:** segments (TTS streams) play strictly in stream-index order. A stream is
///   announced when it is opened (chunk without audio), so playout waits for it even when a later
///   stream delivers audio first, until its audio or its end marker arrives.
/// - **Adaptive start delay:** a segment starts once it has waited long enough that, judging by
///   the arrival curves of recent segments, it won't starve mid-sentence (p90 + margin) and has
///   some audio buffered, or when it is complete. Starvation is only allowed *between* segments,
///   where it is a natural pause.
/// - **Rebuffering:** a segment that starved anyway continues only with a small buffer again (or
///   when complete), so one stall gives one pause instead of stutter.
/// - **Pause shaping:** leading/trailing silence of TTS output is trimmed and replaced by a
///   defined pause depending on the segment boundary (sentence / clause / soft).
/// - **Catch-up:** with growing backlog, pauses are shortened first, then speech is played
///   slightly faster (pitch-preserving, via [PcmOutput.setSpeed]).
/// - Feeds a [PcmOutput] with a small lookahead, so ordering and timing decisions stay here.
class PlayoutScheduler {
  // --- start delay estimation
  static const double initialTargetDelay = 2.5;
  static const double minTargetDelay = 0.5;
  static const double maxTargetDelay = 8.0;
  static const double targetMargin = 0.3;
  static const int historySize = 10;
  static const double targetDecay = 0.85;

  /// Audio a segment needs buffered to start once the target delay has passed (a stall right
  /// after the first chunk would otherwise start it nearly empty) ...
  static const double minStartBufferSeconds = 0.3;

  /// ... but it waits for that at most this much longer than the target delay.
  static const double maxStartBufferWaitSeconds = 1.0;

  // --- rebuffering after mid-segment starvation
  /// Audio to collect before a starved segment continues: this share of the target delay,
  /// within [minRebufferSeconds]..[maxRebufferSeconds]. The same time is the longest wait.
  static const double rebufferTargetShare = 0.3;
  static const double minRebufferSeconds = 0.5;
  static const double maxRebufferSeconds = 1.5;
  static const int rebufferFadeInSamples = 120; // 5 ms

  // --- ordering
  /// Safety net: longest wait for a segment that neither delivers audio nor ends while later
  /// segments are ready. Normally the TTS stream manager ends such a stream first (end fallback).
  static const int maxSegmentWaitMs = 10000;

  // --- pause shaping
  static const int sentencePauseMs = 350;
  static const int clausePauseMs = 150;
  static const int softPauseMs = 80;
  static const int maxInternalPauseMs = 400;
  static const int minInternalPauseMs = 60;
  static const double silenceThresholdDbfs = -45.0;
  static const int analysisFrameMs = 10;
  static const int silenceKeepMs = 30;

  // --- catch-up
  static const double maxCatchUpSpeed = 1.25;
  static const double emergencySpeed = 1.3;
  static const double emergencyBacklogSeconds = 12.0;
  static const double speedRampStep = 0.05;

  /// Audio handed to the output ahead of playback. Covers stalls of the Dart isolate (GC, UI
  /// work); ordering and pause decisions only happen at segment boundaries.
  static const double outputLookaheadSeconds = 1.0;

  final int sampleRate;
  PcmOutput? _output;
  StreamSubscription<PcmOutputStatus>? _outputSub;

  double outputGain = 1.0;

  final SplayTreeMap<int, _Segment> _segments = SplayTreeMap();
  final Map<String, _Segment> _segmentsById = {};
  final List<double> _needHistory = [];
  int? _lastFinishedIndex;
  SegmentBoundary? _pendingPauseBoundary;
  bool _flushAll = false;

  double _targetDelaySeconds = initialTargetDelay;
  double _speed = 1.0;
  double _pauseScale = 1.0;
  int _lateSegmentsDropped = 0;
  String? _lastLateSegmentId;
  int _underruns = 0;
  int _segmentsPlayed = 0;
  double _playedSeconds = 0;
  int _deviceUnderruns = 0;
  int _feedUnderruns = 0;
  double _ttsLatencySeconds = 0.0;
  bool _hasRecentLateDrop = false;
  Timer? _lateDropFlashTimer;
  Timer? _wakeTimer;
  DateTime? _wakeAt;
  bool _feeding = false;
  bool _waitingForStart = false;
  int? _catchUpEvaluatedFor;

  final _statusController = StreamController<AdaptiveBufferStatus>.broadcast();
  Stream<AdaptiveBufferStatus> get onStatusChanged => _statusController.stream;

  PlayoutScheduler({PcmOutput? output, this.sampleRate = 24000}) {
    if (output != null) attachOutput(output);
  }

  void attachOutput(PcmOutput output) {
    _outputSub?.cancel();
    _output = output;
    _outputSub = output.status.listen(_onOutputStatus);
  }

  // ------------------------------------------------------------------ getters

  double get targetDelaySeconds => _targetDelaySeconds;
  double get currentPlaybackSpeed => _speed;
  int get lateSegmentsDropped => _lateSegmentsDropped;
  int get underruns => _underruns;

  /// The output device ran dry although audio of the running segment was ready (feeding stalled).
  int get feedUnderruns => _feedUnderruns;
  double get pauseScale => _pauseScale;
  bool get isPreRolling => _waitingForStart;
  double get ttsLatencySeconds => _ttsLatencySeconds;
  bool get hasRecentLateDrop => _hasRecentLateDrop;

  /// Totals since the last reset, for the periodic session statistics in the log.
  String get statsSummary => '$_segmentsPlayed segments, ${_playedSeconds.toStringAsFixed(0)}s played, '
      'underruns $_underruns (feed $_feedUnderruns), late dropped $_lateSegmentsDropped, '
      'target ${_targetDelaySeconds.toStringAsFixed(2)}s, backlog ${backlogSeconds.toStringAsFixed(1)}s, '
      'speed ${_speed.toStringAsFixed(2)}x';

  /// Audio waiting in the scheduler (not yet handed to the output).
  double get queuedSeconds => _segments.values.fold(0.0, (s, seg) => s + seg.pendingSeconds);

  /// Total backlog: scheduler queue + output buffer.
  double get backlogSeconds => queuedSeconds + (_output?.queuedSeconds ?? 0.0);

  AdaptiveBufferStatus get currentStatus => AdaptiveBufferStatus(
        targetDelaySeconds: _targetDelaySeconds,
        currentBufferDurationSeconds: backlogSeconds,
        currentPlaybackSpeed: _speed,
        lateSegmentsDropped: _lateSegmentsDropped,
        isPreRolling: _waitingForStart,
        ttsLatencySeconds: _ttsLatencySeconds,
        hasRecentLateDrop: _hasRecentLateDrop,
        underruns: _underruns,
        pauseScale: _pauseScale,
      );

  void _notifyStatus() {
    if (!_statusController.isClosed) _statusController.add(currentStatus);
  }

  // ------------------------------------------------------------------ lifecycle

  Future<void> start() async {
    await _output?.start(sampleRate: sampleRate);
    await _output?.setSpeed(1.0);
  }

  /// Stops playback immediately and clears all state.
  Future<void> stop() async {
    reset();
    await _output?.flush();
    await _output?.stop();
  }

  /// Drops everything queued or buffered and silences the output at once; playback stays ready
  /// for new segments (e.g. reading aloud switched off).
  Future<void> clear() async {
    reset();
    await _output?.flush();
  }

  /// Plays everything queued without further start delays (e.g. translation stopping).
  void flushPreRoll() {
    _flushAll = true;
    _feed();
  }

  void reset() {
    for (final seg in _segments.values) {
      _logSummary(seg);
    }
    _segments.clear();
    _segmentsById.clear();
    _needHistory.clear();
    _lastFinishedIndex = null;
    _pendingPauseBoundary = null;
    _flushAll = false;
    _targetDelaySeconds = initialTargetDelay;
    _speed = 1.0;
    _pauseScale = 1.0;
    _lateSegmentsDropped = 0;
    _lastLateSegmentId = null;
    _underruns = 0;
    _segmentsPlayed = 0;
    _playedSeconds = 0;
    _feedUnderruns = 0;
    _ttsLatencySeconds = 0.0;
    _hasRecentLateDrop = false;
    _lateDropFlashTimer?.cancel();
    _cancelWake();
    _waitingForStart = false;
    _catchUpEvaluatedFor = null;
    _notifyStatus();
  }

  void dispose() {
    _lateDropFlashTimer?.cancel();
    _cancelWake();
    _outputSub?.cancel();
    _statusController.close();
  }

  // ------------------------------------------------------------------ input

  /// Prior from the measured TTS latency (first text -> first audio) of a stream.
  void reportSectionLatency(double latencySeconds) {
    if (latencySeconds <= 0) return;
    _ttsLatencySeconds = latencySeconds;
    _notifyStatus();
  }

  /// Adds audio of a TTS stream. A chunk without audio that is not the last one announces the
  /// stream (sent when it is opened): playout then waits for it instead of overtaking it.
  void addChunk(SequencedAudioDelta delta) {
    final index = delta.streamIndex;
    final finished = _lastFinishedIndex;
    if (finished != null && index <= finished && !_segmentsById.containsKey(delta.streamId)) {
      if (delta.bytes.isNotEmpty) _registerLateDrop(delta);
      return;
    }

    final seg = _segmentsById[delta.streamId] ??= _createSegment(delta.streamId, index);

    if (delta.isLastInStream) {
      seg.ended = true;
      if (delta.boundary != null) seg.boundary = delta.boundary!;
    }

    if (delta.bytes.isNotEmpty) {
      seg.firstArrival ??= delta.receivedAt;
      seg.blockedSince = null;
      seg.arrivals.add((delta.receivedAt, seg.received));
      seg.received += delta.durationSeconds;
      seg.pending.add(delta);
    }

    _feed();
  }

  /// Drops the audio received for segment [streamId] if none of it was handed to the output
  /// yet, so its TTS stream can be synthesized again as a whole. The segment keeps its place.
  /// Returns false if it already plays (or is unknown): then nothing is dropped.
  bool discardSegment(String streamId) {
    final seg = _segmentsById[streamId];
    if (seg == null || seg.started) return false;
    AppLogger.info(
      '$streamId: ${seg.pendingSeconds.toStringAsFixed(2)}s of unplayed audio '
      'discarded (stream is synthesized again)',
      tag: 'PlayoutScheduler',
    );
    seg.pending.clear();
    seg.arrivals.clear();
    seg.received = 0;
    seg.firstArrival = null;
    seg.blockedSince = null;
    seg.ended = false;
    _feed();
    return true;
  }

  _Segment _createSegment(String id, int index) {
    final seg = _Segment(id, index);
    _segments[index] = seg;
    return seg;
  }

  /// Audio for a segment playout has already moved past (it was skipped after
  /// [maxSegmentWaitMs]); playing it now would break the order.
  void _registerLateDrop(SequencedAudioDelta delta) {
    if (_lastLateSegmentId == delta.streamId) return; // one event per segment
    _lastLateSegmentId = delta.streamId;
    _lateSegmentsDropped++;
    _hasRecentLateDrop = true;
    _lateDropFlashTimer?.cancel();
    _lateDropFlashTimer = Timer(const Duration(milliseconds: 500), () {
      _hasRecentLateDrop = false;
      _notifyStatus();
    });
    AppLogger.warning(
      'late audio for already finished segment ${delta.streamId}; dropped',
      tag: 'PlayoutScheduler',
    );
  }

  // ------------------------------------------------------------------ output feedback

  void _onOutputStatus(PcmOutputStatus status) {
    final current = _currentSegment();
    if (status.deviceUnderruns > _deviceUnderruns && current != null && current.started && current.pending.isNotEmpty) {
      // The device buffer also runs empty at every natural pause; only this case is a fault.
      _feedUnderruns++;
      AppLogger.warning(
        'device underrun with ${current.pendingSeconds.toStringAsFixed(2)}s of '
        '${current.id} ready (feeding stalled; total $_feedUnderruns)',
        tag: 'PlayoutScheduler',
      );
    }
    _deviceUnderruns = status.deviceUnderruns;
    if (status.isIdle && current != null && current.started && !current.ended && current.pending.isEmpty) {
      if (!current.starving) {
        current.starving = true;
        current.rebuffering = true;
        current.rebufferSince = null;
        current.underruns++;
        _underruns++;
        AppLogger.warning(
          'underrun: segment ${current.id} starved mid-segment '
          '(start delay ${_targetDelaySeconds.toStringAsFixed(2)}s too short)',
          tag: 'PlayoutScheduler',
        );
        // React immediately for the next segments; the exact need is learned at segment end.
        _targetDelaySeconds = math.min(maxTargetDelay, _targetDelaySeconds + 0.5);
      }
    }
    _feed();
  }

  // ------------------------------------------------------------------ playout

  _Segment? _currentSegment() => _segments.isEmpty ? null : _segments[_segments.firstKey()];

  void _feed() {
    if (_feeding) return;
    _feeding = true;
    try {
      final output = _output;
      if (output != null) {
        while (output.queuedSeconds < outputLookaheadSeconds) {
          final item = _nextItem(clock.now());
          if (item == null) break;
          output.write(item.$1, segmentId: item.$2).catchError((Object e) {
            AppLogger.warning('PcmOutput write failed: $e', tag: 'PlayoutScheduler');
          });
        }
      }
    } finally {
      _feeding = false;
    }
    _notifyStatus();
  }

  /// Next piece of audio to hand to the output: (pcm bytes, segmentId), or null if nothing is ready.
  (Uint8List, String)? _nextItem(DateTime now) {
    while (true) {
      final seg = _currentSegment();
      if (seg == null) {
        _waitingForStart = false;
        return null;
      }

      if (!seg.started) {
        if (seg.pending.isEmpty) {
          if (seg.ended) {
            _finishSegment(seg); // stream without audio
            continue;
          }
          // Announced, no audio yet: later segments wait for it.
          _waitingForStart = false;
          if (_skipBlocked(seg, now)) continue;
          return null;
        }
        if (!_canStart(seg, now)) {
          _waitingForStart = true;
          return null;
        }
        _waitingForStart = false;
        if (_catchUpEvaluatedFor != seg.index) {
          _catchUpEvaluatedFor = seg.index;
          _updateCatchUp();
        }

        // Defined pause after the previous segment (shortened when behind).
        final pauseBoundary = _pendingPauseBoundary;
        if (pauseBoundary != null) {
          _pendingPauseBoundary = null;
          final pauseMs = (_basePauseMs(pauseBoundary) * _pauseScale).round();
          if (pauseMs > 0) return (_silence(pauseMs), seg.id);
        }
        _startSegment(seg, now);
      }

      if (seg.pending.isNotEmpty) {
        if (seg.rebuffering) {
          if (!_rebuffered(seg, now)) {
            _waitingForStart = true;
            return null;
          }
          _waitingForStart = false;
        }
        final chunk = seg.pending.removeAt(0);
        seg.emitted += chunk.durationSeconds;
        seg.starving = false;
        var pcm = _shape(seg, chunk.bytes);
        if (pcm.isEmpty) continue;
        if (seg.fadeInNext) {
          seg.fadeInNext = false;
          pcm = applyPcm16EdgeSmoothing(pcm, fadeIn: true, fadeSamples: rebufferFadeInSamples);
        }
        return (outputGain != 1.0 ? amplifyPcm16(pcm, outputGain) : pcm, seg.id);
      }

      if (seg.ended) {
        _finishSegment(seg);
        continue;
      }

      // Started, not ended, nothing queued: starving (more audio is on its way).
      if (_skipBlocked(seg, now)) continue;
      return null;
    }
  }

  /// [seg] is next in order but has nothing to play and has not ended. Later segments wait for
  /// it; it is only given up (returns true) when stopping or after [maxSegmentWaitMs].
  bool _skipBlocked(_Segment seg, DateTime now) {
    final blockedSince = seg.blockedSince ??= now;
    if (_segments.length < 2) return false;
    final waitedMs = now.difference(blockedSince).inMilliseconds;
    if (!_flushAll && waitedMs < maxSegmentWaitMs) {
      _scheduleWake(Duration(milliseconds: maxSegmentWaitMs - waitedMs));
      return false;
    }
    AppLogger.warning(
      'segment ${seg.id} delivered no audio for ${waitedMs}ms without ending; moving on',
      tag: 'PlayoutScheduler',
    );
    _finishSegment(seg);
    return true;
  }

  bool _canStart(_Segment seg, DateTime now) {
    if (_flushAll || seg.ended) return true;
    final first = seg.firstArrival!;
    final waitedSeconds = now.difference(first).inMilliseconds / 1000.0;
    if (waitedSeconds < _targetDelaySeconds) {
      _wakeInSeconds(_targetDelaySeconds - waitedSeconds);
      return false;
    }
    // Waited long enough; with too little audio buffered (arrival stalled) give it a bit longer.
    if (seg.pendingSeconds >= minStartBufferSeconds) return true;
    final latest = _targetDelaySeconds + maxStartBufferWaitSeconds;
    if (waitedSeconds >= latest) return true;
    _wakeInSeconds(latest - waitedSeconds);
    return false;
  }

  double get _rebufferSeconds =>
      (_targetDelaySeconds * rebufferTargetShare).clamp(minRebufferSeconds, maxRebufferSeconds);

  /// Whether a segment that ran dry mid-speech may continue: enough audio collected, complete,
  /// or the audio that arrived first has waited as long as the buffer it was waiting for.
  bool _rebuffered(_Segment seg, DateTime now) {
    final need = _rebufferSeconds;
    final since = seg.rebufferSince ??= seg.pending.first.receivedAt;
    final waitedSeconds = now.difference(since).inMilliseconds / 1000.0;
    final buffered = seg.pendingSeconds;
    if (!_flushAll && !seg.ended && buffered < need && waitedSeconds < need) {
      _wakeInSeconds(need - waitedSeconds);
      return false;
    }
    seg.rebuffering = false;
    seg.rebufferSince = null;
    seg.fadeInNext = true;
    AppLogger.info(
      '${seg.id} continues after underrun (rebuffered ${buffered.toStringAsFixed(2)}s '
      'in ${waitedSeconds.toStringAsFixed(2)}s, wanted ${need.toStringAsFixed(2)}s, ended=${seg.ended})',
      tag: 'PlayoutScheduler',
    );
    return true;
  }

  void _wakeInSeconds(double seconds) => _scheduleWake(Duration(milliseconds: (seconds * 1000).ceil() + 1));

  void _startSegment(_Segment seg, DateTime now) {
    seg.started = true;
    seg.startWaited = now.difference(seg.firstArrival ?? now).inMilliseconds / 1000.0;
    seg.startBuffered = seg.pendingSeconds;
    seg.startComplete = seg.ended;
    seg.startBacklog = backlogSeconds;
    seg.startSpeed = _speed;
    seg.startPauseScale = _pauseScale;
    // Its first sample is heard once the audio already handed to the output has played.
    seg.textToAudible =
        now.difference(seg.createdAt).inMilliseconds / 1000.0 + (_output?.queuedSeconds ?? 0.0) / _speed;
  }

  void _finishSegment(_Segment seg) {
    _segments.remove(seg.index);
    _segmentsById.remove(seg.id);
    _lastFinishedIndex = math.max(_lastFinishedIndex ?? seg.index, seg.index);
    if (seg.started) {
      _pendingPauseBoundary = seg.boundary;
      _segmentsPlayed++;
      _playedSeconds += seg.emitted;
      _learnNeed(seg);
    }
    _logSummary(seg);
  }

  /// Minimum start delay that would have avoided starvation for [seg] at 1.0x.
  void _learnNeed(_Segment seg) {
    final first = seg.firstArrival;
    if (first == null || seg.arrivals.isEmpty) return;
    double need = 0.0;
    for (final (at, before) in seg.arrivals) {
      final lag = at.difference(first).inMilliseconds / 1000.0 - before;
      if (lag > need) need = lag;
    }
    _needHistory.add(need);
    if (_needHistory.length > historySize) _needHistory.removeAt(0);
    final sorted = [..._needHistory]..sort();
    final p90 = sorted[((sorted.length - 1) * 0.9).round()];
    final previous = _targetDelaySeconds;
    final computed = (p90 + targetMargin).clamp(minTargetDelay, maxTargetDelay);
    // Asymmetric adaptation: raise immediately, lower gradually (max 15% per segment).
    _targetDelaySeconds = computed >= previous ? computed : math.max(computed, previous * targetDecay);
    seg.need = need;
    seg.targetBefore = previous;
    seg.targetAfter = _targetDelaySeconds;
  }

  // ------------------------------------------------------------------ catch-up

  void _updateCatchUp() {
    final excess = backlogSeconds - _targetDelaySeconds;
    double pauseScale;
    double targetSpeed;
    if (backlogSeconds >= emergencyBacklogSeconds) {
      pauseScale = 0.0;
      targetSpeed = emergencySpeed;
    } else {
      pauseScale = excess <= 0.5 ? 1.0 : (excess >= 2.0 ? 0.2 : 1.0 - (excess - 0.5) / 1.5 * 0.8);
      targetSpeed = excess <= 2.0
          ? 1.0
          : math.min(maxCatchUpSpeed, 1.0 + (excess - 2.0) / 4.0 * (maxCatchUpSpeed - 1.0));
    }
    _pauseScale = pauseScale;

    // Gentle ramp, applied at segment boundaries only.
    double next = _speed;
    if (targetSpeed > _speed) {
      next = math.min(targetSpeed, _speed + speedRampStep);
    } else if (targetSpeed < _speed) {
      next = math.max(targetSpeed, _speed - speedRampStep);
    }
    if ((next - _speed).abs() > 0.001) {
      _speed = double.parse(next.toStringAsFixed(2));
      _output?.setSpeed(_speed);
    }
  }

  int _basePauseMs(SegmentBoundary b) => switch (b) {
        SegmentBoundary.sentence => sentencePauseMs,
        SegmentBoundary.clause => clausePauseMs,
        SegmentBoundary.soft => softPauseMs,
      };

  // ------------------------------------------------------------------ silence shaping

  int get _frameBytes => sampleRate * analysisFrameMs ~/ 1000 * 2;

  late final double _silenceAmplitude = 32768.0 * math.pow(10, silenceThresholdDbfs / 20);

  bool _isSilentFrame(Uint8List pcm, int start, int end) {
    final data = ByteData.sublistView(pcm, start, end);
    final n = (end - start) ~/ 2;
    if (n == 0) return true;
    double sum = 0;
    for (var i = 0; i < n; i++) {
      final s = data.getInt16(i * 2, Endian.little).toDouble();
      sum += s * s;
    }
    return math.sqrt(sum / n) < _silenceAmplitude;
  }

  Uint8List _silence(int ms) => Uint8List(sampleRate * ms ~/ 1000 * 2);

  /// Trims leading silence of a segment and holds trailing silence back. Held silence is only
  /// emitted (capped) if more speech follows in the same segment; at segment end it is replaced
  /// by the boundary pause.
  Uint8List _shape(_Segment seg, Uint8List pcm) {
    final fb = _frameBytes;
    final frames = (pcm.length + fb - 1) ~/ fb;
    int firstSpeech = -1, lastSpeech = -1;
    for (var f = 0; f < frames; f++) {
      final start = f * fb;
      final end = math.min(pcm.length, start + fb);
      if (!_isSilentFrame(pcm, start, end)) {
        if (firstSpeech < 0) firstSpeech = f;
        lastSpeech = f;
      }
    }

    if (firstSpeech < 0) {
      // Entire chunk is silence.
      if (seg.speechStarted) seg.heldSilence = _concat(seg.heldSilence, pcm);
      return Uint8List(0);
    }

    final keepFrames = silenceKeepMs ~/ analysisFrameMs;
    int from = 0;
    bool fadeIn = false;
    final out = BytesBuilder(copy: false);
    if (!seg.speechStarted) {
      from = math.max(0, firstSpeech - keepFrames) * fb;
      seg.speechStarted = true;
      fadeIn = true;
    } else if (seg.heldSilence != null) {
      out.add(_capInternalPause(seg.heldSilence!));
    }
    seg.heldSilence = null;

    final speechEnd = math.min(pcm.length, (lastSpeech + 1 + keepFrames) * fb);
    out.add(Uint8List.sublistView(pcm, from, speechEnd));
    if (speechEnd < pcm.length) {
      seg.heldSilence = Uint8List.fromList(Uint8List.sublistView(pcm, speechEnd));
    }

    final result = out.takeBytes();
    if (fadeIn) {
      return applyPcm16EdgeSmoothing(result, fadeIn: true, fadeOut: false, fadeSamples: 48);
    }
    return result;
  }

  Uint8List _capInternalPause(Uint8List silence) {
    final capMs = math.max(minInternalPauseMs, (maxInternalPauseMs * _pauseScale).round());
    final capBytes = sampleRate * capMs ~/ 1000 * 2;
    if (silence.length <= capBytes) return silence;
    return Uint8List.sublistView(silence, 0, capBytes);
  }

  Uint8List _concat(Uint8List? a, Uint8List b) {
    if (a == null || a.isEmpty) return Uint8List.fromList(b);
    final r = Uint8List(a.length + b.length);
    r.setRange(0, a.length, a);
    r.setRange(a.length, r.length, b);
    return r;
  }

  // ------------------------------------------------------------------ timers / logging

  void _scheduleWake(Duration after) {
    final at = clock.now().add(after);
    if (_wakeTimer != null && _wakeAt != null && !_wakeAt!.isAfter(at)) return;
    _wakeTimer?.cancel();
    _wakeAt = at;
    _wakeTimer = Timer(after, () {
      _wakeTimer = null;
      _wakeAt = null;
      _feed();
    });
  }

  void _cancelWake() {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _wakeAt = null;
  }

  /// One line per segment with everything needed to judge the playout afterwards:
  /// - `text→audible`: first text of the sentence sent to TTS until its audio is heard
  ///   (TTS latency + start delay + waiting behind earlier segments);
  /// - `start waited … (buffered …, complete|partial)`: state when playout began;
  /// - `need`: start delay that would have been just enough; `target`: learned delay before→after.
  void _logSummary(_Segment seg) {
    if (seg.received == 0) return;
    String f(double v) => v.toStringAsFixed(2);
    if (!seg.started) {
      AppLogger.info('${seg.id}: received ${f(seg.received)}s, not played', tag: 'PlayoutScheduler');
      return;
    }
    final unplayed = seg.received - seg.emitted;
    AppLogger.info(
      '${seg.id}: played ${f(seg.emitted)}s, text→audible ${f(seg.textToAudible)}s, '
      'start waited ${f(seg.startWaited)}s (buffered ${f(seg.startBuffered)}s, '
      '${seg.startComplete ? 'complete' : 'partial'})'
      '${seg.need != null ? ', need ${f(seg.need!)}s, target ${f(seg.targetBefore!)}→${f(seg.targetAfter!)}s' : ''}'
      ', backlog ${f(seg.startBacklog)}s, speed ${f(seg.startSpeed)}x, pauses ${(seg.startPauseScale * 100).round()}%'
      '${seg.underruns > 0 ? ', underruns ${seg.underruns}' : ''}'
      '${unplayed.abs() > 0.001 ? ', unplayed ${f(unplayed)}s' : ''}',
      tag: 'PlayoutScheduler',
    );
  }
}

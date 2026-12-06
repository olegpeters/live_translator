import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;

import '../audio/playout_scheduler.dart' show SegmentBoundary;
import 'translation_segmenter.dart';

/// Audio of one TTS stream, with a sequence number for playout ordering. Without audio it is
/// the stream's announcement (sent when the stream is opened, [isLast] false) or its end marker.
class TtsAudioEvent {
  final String streamId;

  /// `streamIndex * 1000000 + chunkIndex`; monotonic within a session (also across reconnects).
  final int sequenceNumber;
  final Uint8List bytes;
  final bool isLast;
  final SegmentBoundary? boundary;

  /// First text sent -> first audio received, reported once per stream.
  final double? latencySeconds;

  const TtsAudioEvent({
    required this.streamId,
    required this.sequenceNumber,
    required this.bytes,
    this.isLast = false,
    this.boundary,
    this.latencySeconds,
  });
}

class _TtsStream {
  final String id;
  final int index;
  final StringBuffer text = StringBuffer();
  bool textEnded = false;
  SegmentBoundary boundary = SegmentBoundary.sentence;
  bool configured = false;
  bool audioReceived = false;
  bool endEmitted = false;
  bool retryPending = false;
  int retries = 0;
  int chunkCounter = 0;
  DateTime? firstTextAt;

  /// Last config / text sent or message received (stall detection).
  DateTime? lastActivity;
  bool latencyReported = false;

  // --- for the one log line written when the stream is removed
  int pieces = 0;
  final List<int> errors = [];
  DateTime? lastTextAt;
  int maxTextGapMs = 0;
  double? firstAudioSeconds;
  int audioBytes = 0;
  int audioChunks = 0;
  DateTime? firstAudioAt;
  DateTime? lastAudioAt;
  Timer? endFallback;

  _TtsStream(this.id, this.index);
}

/// Manages Soniox realtime TTS streams on one WebSocket connection.
///
/// - One stream per [TextPiece] segment (opened on the first piece, closed by `isEnd`).
/// - Every stream is announced to playout when it is opened and always gets an end marker
///   (termination, error or [endFallbackTimeout]), so playout can wait for a slow stream
///   instead of overtaking it.
/// - At most [maxConcurrentStreams] streams are configured at once (Soniox limit: 5);
///   further streams wait and are configured when one terminates.
/// - Errors without audio yet (429 / 408 / 5xx) are retried with the *same* stream id after
///   termination, so playout order is preserved. Otherwise the stream gets an end marker.
/// - [onConnectionReset] re-sends streams that produced no audio yet. A stream with partial
///   audio is synthesized again as a whole if playout has not started it ([discardUnplayed]),
///   otherwise it is ended (re-synthesizing would duplicate speech).
/// - Stall detection: a stream whose text is complete must keep delivering. If nothing arrives
///   for [stallTimeout], [onStalled] is called so the connection can be replaced.
class TtsStreamManager {
  static const int maxConcurrentStreams = 4;
  static const int maxRetries = 2;
  static const Duration endFallbackTimeout = Duration(seconds: 8);
  static const Set<int> retryableErrors = {408, 429, 500, 503};

  /// Bounds of [stallTimeout] before it is doubled after repeated stalls.
  static const Duration minStallTimeout = Duration(seconds: 3);
  static const Duration maxStallTimeout = Duration(seconds: 6);

  final void Function(Map<String, dynamic> message) send;
  final Map<String, dynamic> Function(String streamId) configFor;
  final void Function(TtsAudioEvent event) onAudio;
  final void Function(String message, {bool warning}) log;

  /// Drops the audio playout holds for a stream if none of it was played yet (returns true).
  final bool Function(String streamId) discardUnplayed;

  /// A stream with complete text got no message for [stallTimeout].
  final void Function()? onStalled;

  double _lastLatencySeconds = 0.0;
  int _stallStrikes = 0;
  Timer? _stallTimer;

  int _streamIndex = 1;
  _TtsStream? _open;
  final Map<String, _TtsStream> _streams = {};
  final List<_TtsStream> _waiting = [];

  TtsStreamManager({
    required this.send,
    required this.configFor,
    required this.onAudio,
    void Function(String message, {bool warning})? log,
    bool Function(String streamId)? discardUnplayed,
    this.onStalled,
  })  : log = log ?? ((_, {bool warning = false}) {}),
        discardUnplayed = discardUnplayed ?? ((_) => false);

  /// Silence tolerated from a stream whose text is complete: 3x the last measured TTS latency
  /// within [minStallTimeout]..[maxStallTimeout], doubled per stall in a row (max 4x) so a
  /// slow server is not reconnected over and over. Audio resets the doubling.
  Duration get stallTimeout {
    final baseMs = (_lastLatencySeconds * 3000).round().clamp(
          minStallTimeout.inMilliseconds,
          maxStallTimeout.inMilliseconds,
        );
    return Duration(milliseconds: baseMs * (1 << (_stallStrikes > 2 ? 2 : _stallStrikes)));
  }

  bool get hasOpenStream => _open != null;
  int get activeStreamCount => _streams.values.where((s) => s.configured).length;
  int get nextStreamIndex => _streamIndex + 1;

  /// New translation session: stream indices restart.
  void resetSession() {
    for (final s in _streams.values) {
      s.endFallback?.cancel();
    }
    _streams.clear();
    _waiting.clear();
    _open = null;
    _streamIndex = 1;
    _stallTimer?.cancel();
    _stallStrikes = 0;
    _lastLatencySeconds = 0.0;
  }

  /// Forgets all streams (their connection was closed, e.g. reading aloud switched off).
  /// Unlike [resetSession], stream indices continue, so later audio is not taken for late chunks.
  void abandonAll() {
    for (final s in _streams.values) {
      s.endFallback?.cancel();
    }
    _streams.clear();
    _waiting.clear();
    _open = null;
    _stallTimer?.cancel();
  }

  void sendPiece(TextPiece piece) {
    var stream = _open;
    if (stream == null) {
      if (piece.text.trim().isEmpty) return; // nothing to synthesize
      _streamIndex++;
      stream = _TtsStream('stream-$_streamIndex', _streamIndex);
      _streams[stream.id] = stream;
      _open = stream;
      // Announce the stream: playout keeps its place until audio or the end marker arrives.
      onAudio(TtsAudioEvent(streamId: stream.id, sequenceNumber: stream.index * 1000000, bytes: Uint8List(0)));
      if (activeStreamCount < maxConcurrentStreams) {
        _configure(stream);
      } else {
        _waiting.add(stream);
        log('TTS concurrency limit reached; ${stream.id} waiting (${_waiting.length} queued)');
      }
    }

    final now = clock.now();
    stream.firstTextAt ??= now;
    if (piece.text.isNotEmpty) {
      final last = stream.lastTextAt;
      if (last != null) {
        final gapMs = now.difference(last).inMilliseconds;
        if (gapMs > stream.maxTextGapMs) stream.maxTextGapMs = gapMs;
      }
      stream.lastTextAt = now;
      stream.pieces++;
    }
    stream.text.write(piece.text);
    if (piece.isEnd) {
      stream.textEnded = true;
      if (piece.boundary != null) stream.boundary = piece.boundary!;
      _open = null;
      _armEndFallback(stream);
    }
    if (stream.configured) {
      _sendText(stream, piece.text, piece.isEnd);
    }
    _armStallTimer();
  }

  void _configure(_TtsStream stream) {
    stream.configured = true;
    stream.lastActivity = clock.now();
    if (stream.textEnded) _armEndFallback(stream); // a retry gets the full time again
    send(configFor(stream.id));
    // Replay text accumulated while waiting (or for a retry) in one message.
    final text = stream.text.toString();
    if (text.isNotEmpty || stream.textEnded) {
      _sendText(stream, text, stream.textEnded);
    }
  }

  void _sendText(_TtsStream stream, String text, bool end) {
    if (text.isEmpty && !end) return;
    stream.lastActivity = clock.now();
    send({'stream_id': stream.id, 'text': text, 'text_end': end});
  }

  void _armEndFallback(_TtsStream stream) {
    stream.endFallback?.cancel();
    stream.endFallback = Timer(endFallbackTimeout, () {
      _emitEnd(stream);
      _remove(stream, reason: 'no termination within ${endFallbackTimeout.inSeconds}s');
    });
  }

  /// Handles a JSON message from the TTS WebSocket.
  void handleMessage(Map<String, dynamic> msg) {
    final id = msg['stream_id'] as String?;
    final stream = id == null ? null : _streams[id];
    if (stream == null) {
      if (msg['audio'] != null) log('TTS audio for unknown/finished stream $id dropped');
      return;
    }
    stream.lastActivity = clock.now();
    try {
      _handleStreamMessage(stream, msg);
    } finally {
      _armStallTimer();
    }
  }

  void _handleStreamMessage(_TtsStream stream, Map<String, dynamic> msg) {
    final id = stream.id;

    final errorCode = (msg['error_code'] as num?)?.toInt();
    if (errorCode != null) {
      log('Soniox TTS error ($id): $errorCode ${msg['error_type'] ?? ''} - ${msg['error_message'] ?? ''}',
          warning: true);
      stream.errors.add(errorCode);
      if (retryableErrors.contains(errorCode) && stream.retries < maxRetries && _restartable(stream)) {
        stream.retryPending = true;
        stream.retries++;
        stream.configured = false;
      } else {
        _emitEnd(stream);
      }
      // The server follows up with {"terminated": true}; the retry / removal happens there.
      return;
    }

    final audio = msg['audio'] as String?;
    final audioEnd = msg['audio_end'] == true;
    if (audio != null && audio.isNotEmpty) {
      final bytes = base64Decode(audio);
      double? latency;
      if (!stream.latencyReported && stream.firstTextAt != null) {
        stream.latencyReported = true;
        latency = clock.now().difference(stream.firstTextAt!).inMilliseconds / 1000.0;
        _lastLatencySeconds = latency;
        stream.firstAudioSeconds = latency;
      }
      stream.audioReceived = true;
      stream.audioBytes += bytes.length;
      stream.audioChunks++;
      stream.firstAudioAt ??= clock.now();
      stream.lastAudioAt = clock.now();
      _stallStrikes = 0;
      if (stream.textEnded) _armEndFallback(stream);
      _emitAudio(stream, bytes, isLast: audioEnd, latency: latency);
      if (audioEnd) stream.endEmitted = true;
    } else if (audioEnd) {
      _emitEnd(stream);
    }

    if (msg['terminated'] == true) {
      if (stream.retryPending) {
        stream.retryPending = false;
        final delayMs = 300 * stream.retries;
        log('Retrying TTS ${stream.id} in ${delayMs}ms (attempt ${stream.retries})');
        Timer(Duration(milliseconds: delayMs), () {
          if (_streams.containsKey(stream.id) && !stream.configured) {
            _configure(stream);
            _armStallTimer();
          }
        });
        return;
      }
      _emitEnd(stream);
      _remove(stream, reason: stream.errors.isEmpty ? 'terminated' : 'ended after error');
    }
  }

  /// The TTS WebSocket was replaced by a new connection.
  void onConnectionReset() {
    for (final stream in _streams.values.toList()) {
      if (!_restartable(stream)) {
        final complete = stream.endEmitted;
        _emitEnd(stream);
        _remove(stream,
            configureNext: false,
            reason: complete ? 'connection replaced, audio was complete' : 'cut off by connection loss while playing');
        if (identical(_open, stream)) _open = null;
      } else {
        stream.configured = false;
        stream.retryPending = false;
        if (!_waiting.contains(stream)) _waiting.add(stream);
      }
    }
    _waiting.sort((a, b) => a.index.compareTo(b.index));
    _configureWaiting();
    _armStallTimer();
  }

  /// Whether [stream] can be synthesized again from its start: it produced no audio yet, or
  /// playout has played none of it and drops what it holds (then the stream counts as fresh).
  bool _restartable(_TtsStream stream) {
    if (!stream.audioReceived) return true;
    if (stream.endEmitted || !discardUnplayed(stream.id)) return false;
    log('TTS ${stream.id}: partial audio not played yet, discarded; synthesizing the sentence again');
    stream.audioReceived = false;
    stream.chunkCounter = 0;
    stream.audioBytes = 0;
    stream.audioChunks = 0;
    stream.firstAudioAt = null;
    stream.lastAudioAt = null;
    return true;
  }

  /// Streams that must be delivering: configured and their text is complete.
  Iterable<_TtsStream> get _watched =>
      _streams.values.where((s) => s.configured && s.textEnded && !s.retryPending && s.lastActivity != null);

  void _armStallTimer() {
    _stallTimer?.cancel();
    _stallTimer = null;
    if (onStalled == null) return;
    DateTime? earliest;
    for (final s in _watched) {
      if (earliest == null || s.lastActivity!.isBefore(earliest)) earliest = s.lastActivity;
    }
    if (earliest == null) return;
    final due = earliest.add(stallTimeout).difference(clock.now());
    _stallTimer = Timer(due.isNegative ? Duration.zero : due, _checkStall);
  }

  void _checkStall() {
    final now = clock.now();
    final timeout = stallTimeout;
    final stalled = _watched.where((s) => now.difference(s.lastActivity!) >= timeout).toList();
    if (stalled.isNotEmpty) {
      _stallStrikes++;
      log('TTS stalled: no message for ${stalled.map((s) => s.id).join(', ')} within '
          '${timeout.inMilliseconds} ms (stall $_stallStrikes in a row)',
          warning: true);
      for (final s in _watched) {
        s.lastActivity = now; // one report per stall; the replaced connection starts anew
      }
      onStalled!();
    }
    _armStallTimer();
  }

  void _emitAudio(_TtsStream stream, Uint8List bytes, {bool isLast = false, double? latency}) {
    stream.chunkCounter++;
    onAudio(TtsAudioEvent(
      streamId: stream.id,
      sequenceNumber: stream.index * 1000000 + stream.chunkCounter,
      bytes: bytes,
      isLast: isLast,
      boundary: isLast ? stream.boundary : null,
      latencySeconds: latency,
    ));
  }

  void _emitEnd(_TtsStream stream) {
    if (stream.endEmitted) return;
    stream.endEmitted = true;
    _emitAudio(stream, Uint8List(0), isLast: true);
  }

  void _remove(_TtsStream stream, {bool configureNext = true, required String reason}) {
    stream.endFallback?.cancel();
    _logSummary(stream, reason);
    _streams.remove(stream.id);
    _waiting.remove(stream);
    if (identical(_open, stream)) _open = null;
    if (configureNext) _configureWaiting();
    _armStallTimer();
  }

  void _configureWaiting() {
    while (_waiting.isNotEmpty && activeStreamCount < maxConcurrentStreams) {
      _configure(_waiting.removeAt(0));
    }
  }

  /// One line per stream: how the text arrived (pieces, longest gap between them), how the
  /// audio arrived, and how it ended. Translated text only in debug builds (privacy policy:
  /// the log of a release build holds no translations).
  void _logSummary(_TtsStream stream, String reason) {
    String secs(Duration d) => (d.inMilliseconds / 1000.0).toStringAsFixed(2);
    final first = stream.firstTextAt, lastText = stream.lastTextAt;
    final textSpan = first != null && lastText != null ? lastText.difference(first) : Duration.zero;
    final text = '${stream.text.length} chars in ${stream.pieces} piece${stream.pieces == 1 ? '' : 's'}'
        '${stream.pieces > 1 ? ' over ${secs(textSpan)}s (max gap ${secs(Duration(milliseconds: stream.maxTextGapMs))}s)' : ''}';
    final firstAudio = stream.firstAudioAt, lastAudio = stream.lastAudioAt;
    final audio = firstAudio == null || lastAudio == null
        ? 'no audio'
        : 'first audio after ${stream.firstAudioSeconds?.toStringAsFixed(2) ?? '?'}s, '
            '${(stream.audioBytes / 48000.0).toStringAsFixed(2)}s audio in ${stream.audioChunks} chunks '
            'over ${secs(lastAudio.difference(firstAudio))}s';
    final problems = '${stream.retries > 0 ? ', retries ${stream.retries}' : ''}'
        '${stream.errors.isNotEmpty ? ', errors ${stream.errors.join('/')}' : ''}';
    log(
      'TTS ${stream.id}: $text, $audio$problems, $reason${kReleaseMode ? '' : ' "${stream.text}"'}',
      warning: reason != 'terminated',
    );
  }

  void dispose() => resetSession();
}

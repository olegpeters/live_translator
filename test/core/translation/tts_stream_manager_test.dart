import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:auditorium/core/translation/translation_segmenter.dart';
import 'package:auditorium/core/translation/tts_stream_manager.dart';

void main() {
  late List<Map<String, dynamic>> sent;
  late List<TtsAudioEvent> audio; // audio and end markers
  late List<TtsAudioEvent> announced; // stream announcements (no audio, not last)
  late TtsStreamManager mgr;
  late int stalls;
  late List<(String, bool)> logged; // (message, warning)

  /// [unplayed]: streams whose audio playout has not started (and can therefore drop).
  void setUpMgr({Set<String> unplayed = const {}}) {
    sent = [];
    audio = [];
    announced = [];
    stalls = 0;
    logged = [];
    mgr = TtsStreamManager(
      log: (m, {bool warning = false}) => logged.add((m, warning)),
      send: sent.add,
      configFor: (id) => {'stream_id': id, 'model': 'tts-rt-v2'},
      onAudio: (e) => (e.bytes.isEmpty && !e.isLast ? announced : audio).add(e),
      discardUnplayed: unplayed.contains,
      onStalled: () => stalls++,
    );
  }

  List<String> configured() => sent.where((m) => m.containsKey('model')).map((m) => m['stream_id'] as String).toList();

  Map<String, dynamic> audioMsg(String id, {bool end = false}) =>
      {'stream_id': id, 'audio': base64Encode([1, 2]), 'audio_end': end};

  test('at most 4 streams are configured concurrently; the 5th waits for a termination', () {
    fakeAsync((async) {
      setUpMgr();
      for (var i = 0; i < 5; i++) {
        mgr.sendPiece(TextPiece('Satz $i.', isEnd: true));
      }
      expect(configured(), ['stream-2', 'stream-3', 'stream-4', 'stream-5']);

      mgr.handleMessage(audioMsg('stream-2', end: true));
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});
      expect(configured(), contains('stream-6'));
      // The waiting stream gets its accumulated text in one message, with text_end.
      final textForSix = sent.lastWhere((m) => m['stream_id'] == 'stream-6' && m.containsKey('text'));
      expect(textForSix['text'], 'Satz 4.');
      expect(textForSix['text_end'], isTrue);
      mgr.dispose();
    });
  });

  test('every stream is announced when it is opened, before any audio, in stream order', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Eins '));
      expect(announced.single.streamId, 'stream-2');
      expect(announced.single.sequenceNumber ~/ 1000000, 2);
      mgr.sendPiece(const TextPiece('zwei.', isEnd: true)); // same stream: no second announcement
      for (var i = 0; i < 5; i++) {
        mgr.sendPiece(TextPiece('Satz $i.', isEnd: true)); // the last ones wait for a free slot
      }
      expect(announced.map((a) => a.streamId), [for (var i = 2; i <= 7; i++) 'stream-$i']);
      expect(audio, isEmpty);
      mgr.dispose();
    });
  });

  test('429 before any audio is retried with the same stream id (keeps playout order)', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Привет.', isEnd: true));
      mgr.handleMessage({'stream_id': 'stream-2', 'error_code': 429, 'error_type': 'limit_exceeded'});
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});
      expect(audio, isEmpty); // no end marker: will be retried
      async.elapse(const Duration(milliseconds: 400));
      expect(configured(), ['stream-2', 'stream-2']);
      expect(sent.last['text'], 'Привет.');

      mgr.handleMessage(audioMsg('stream-2', end: true));
      expect(audio.single.sequenceNumber, 2000001);
      mgr.dispose();
    });
  });

  test('error after partial audio ends the stream instead of re-synthesizing', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Привет, мир.', isEnd: true));
      mgr.handleMessage(audioMsg('stream-2'));
      mgr.handleMessage({'stream_id': 'stream-2', 'error_code': 408, 'error_type': 'request_timeout'});
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});
      expect(audio.last.isLast, isTrue);
      expect(audio.last.bytes, isEmpty);
      expect(configured(), ['stream-2']);
      mgr.dispose();
    });
  });

  test('connection reset re-sends streams without audio, ends streams with partial audio', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Eins.', isEnd: true)); // stream-2, gets audio
      mgr.sendPiece(const TextPiece('Zwei.', isEnd: true)); // stream-3, no audio yet
      mgr.handleMessage(audioMsg('stream-2'));
      sent.clear();

      mgr.onConnectionReset();
      expect(audio.where((a) => a.streamId == 'stream-2' && a.isLast && a.bytes.isEmpty), hasLength(1));
      expect(configured(), ['stream-3']);
      expect(sent.last['text'], 'Zwei.');
      mgr.dispose();
    });
  });

  test('connection reset: partial audio that was not played yet is discarded and the stream re-sent', () {
    fakeAsync((async) {
      setUpMgr(unplayed: {'stream-3'});
      mgr.sendPiece(const TextPiece('Eins.', isEnd: true)); // stream-2: already playing
      mgr.sendPiece(const TextPiece('Zwei, noch nicht gespielt.', isEnd: true)); // stream-3
      mgr.handleMessage(audioMsg('stream-2'));
      mgr.handleMessage(audioMsg('stream-3'));
      mgr.handleMessage(audioMsg('stream-3'));
      sent.clear();
      audio.clear();

      mgr.onConnectionReset();
      expect(audio.map((a) => (a.streamId, a.isLast)), [('stream-2', true)]); // only stream-2 is ended
      expect(configured(), ['stream-3']);
      expect(sent.last, {'stream_id': 'stream-3', 'text': 'Zwei, noch nicht gespielt.', 'text_end': true});

      mgr.handleMessage(audioMsg('stream-3', end: true));
      expect(audio.last.sequenceNumber, 3000001); // counts from the start again
      mgr.dispose();
    });
  });

  test('connection reset: a stream whose audio is complete is not synthesized again', () {
    fakeAsync((async) {
      setUpMgr(unplayed: {'stream-2'});
      mgr.sendPiece(const TextPiece('Eins.', isEnd: true));
      mgr.handleMessage(audioMsg('stream-2', end: true)); // complete, only "terminated" missing
      sent.clear();
      mgr.onConnectionReset();
      expect(sent, isEmpty);
      expect(mgr.activeStreamCount, 0);
      mgr.dispose();
    });
  });

  test('error after partial audio is retried when none of that audio was played', () {
    fakeAsync((async) {
      setUpMgr(unplayed: {'stream-2'});
      mgr.sendPiece(const TextPiece('Привет, мир.', isEnd: true));
      mgr.handleMessage(audioMsg('stream-2'));
      mgr.handleMessage({'stream_id': 'stream-2', 'error_code': 503, 'error_type': 'unavailable'});
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});
      async.elapse(const Duration(milliseconds: 400));
      expect(configured(), ['stream-2', 'stream-2']);
      expect(audio.where((a) => a.isLast), isEmpty);
      mgr.dispose();
    });
  });

  test('stall: complete text but no message within the timeout is reported once, then with doubled patience', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Hallo.', isEnd: true));
      async.elapse(const Duration(milliseconds: 2900));
      expect(stalls, 0);
      async.elapse(const Duration(milliseconds: 200)); // 3 s without any message
      expect(stalls, 1);
      expect(mgr.stallTimeout, const Duration(seconds: 6));
      async.elapse(const Duration(milliseconds: 4000)); // 7 s; the end fallback (8 s) is still ahead
      expect(stalls, 1);

      // It delivers after 7 s: the doubling ends; the patience now follows that latency (6 s max),
      // otherwise it would be 12 s.
      mgr.handleMessage(audioMsg('stream-2'));
      expect(mgr.stallTimeout, const Duration(seconds: 6));
      async.elapse(const Duration(milliseconds: 6100)); // ... and stalls mid-audio
      expect(stalls, 2);
      mgr.dispose();
    });
  });

  test('stall: no report while text is still coming or audio keeps arriving', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Ein langer ')); // open stream: silence is normal
      async.elapse(const Duration(seconds: 5));
      expect(stalls, 0);
      mgr.sendPiece(const TextPiece('Satz.', isEnd: true));
      for (var i = 0; i < 10; i++) {
        async.elapse(const Duration(seconds: 1));
        mgr.handleMessage(audioMsg('stream-2'));
      }
      mgr.handleMessage(audioMsg('stream-2', end: true));
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});
      async.elapse(const Duration(seconds: 20));
      expect(stalls, 0);
      mgr.dispose();
    });
  });

  test('stall timeout follows the measured TTS latency (3x, within 3-6 s)', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Hallo.', isEnd: true));
      async.elapse(const Duration(milliseconds: 1500));
      mgr.handleMessage(audioMsg('stream-2', end: true));
      expect(mgr.stallTimeout, const Duration(milliseconds: 4500));
      mgr.dispose();
    });
  });

  test('log: one line per stream with text and audio arrival, nothing per piece or chunk', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Eins zwei '));
      async.elapse(const Duration(milliseconds: 400));
      mgr.handleMessage(audioMsg('stream-2'));
      async.elapse(const Duration(milliseconds: 1200));
      mgr.sendPiece(const TextPiece('drei.', isEnd: true));
      async.elapse(const Duration(milliseconds: 300));
      mgr.handleMessage(audioMsg('stream-2', end: true));
      expect(logged, isEmpty);
      mgr.handleMessage({'stream_id': 'stream-2', 'terminated': true});

      expect(logged, hasLength(1));
      final (line, warning) = logged.single;
      expect(warning, isFalse);
      expect(line, startsWith('TTS stream-2: 15 chars in 2 pieces over 1.60s (max gap 1.60s), '
          'first audio after 0.40s, 0.00s audio in 2 chunks over 1.50s, terminated'));
      mgr.dispose();
    });
  });

  test('log: a stream that ends abnormally is a warning', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Hallo.', isEnd: true));
      async.elapse(TtsStreamManager.endFallbackTimeout);
      final summary = logged.where((l) => l.$1.startsWith('TTS stream-2:')).single;
      expect(summary.$1, contains('no audio, no termination within 8s'));
      expect(summary.$2, isTrue);
      mgr.dispose();
    });
  });

  test('missing termination is covered by the end fallback', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Hallo.', isEnd: true));
      async.elapse(TtsStreamManager.endFallbackTimeout);
      expect(audio.single.isLast, isTrue);
      expect(mgr.activeStreamCount, 0);
      mgr.dispose();
    });
  });

  test('first audio reports the TTS latency once', () {
    fakeAsync((async) {
      setUpMgr();
      mgr.sendPiece(const TextPiece('Hallo '));
      async.elapse(const Duration(milliseconds: 700));
      mgr.handleMessage(audioMsg('stream-2'));
      mgr.handleMessage(audioMsg('stream-2'));
      expect(audio[0].latencySeconds, closeTo(0.7, 0.01));
      expect(audio[1].latencySeconds, isNull);
      mgr.dispose();
    });
  });
}

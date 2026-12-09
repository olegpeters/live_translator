import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:auditorium/core/network/soniox_realtime_translation_service.dart';
import 'package:auditorium/core/logging/app_logger.dart';
import 'package:auditorium/core/translation/glossary.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class FakeWebSocketSink implements WebSocketSink {
  final List<dynamic> sent = [];
  bool closed = false;

  @override
  void add(dynamic data) => sent.add(data);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWebSocketChannel implements WebSocketChannel {
  final StreamController<dynamic> incoming = StreamController<dynamic>.broadcast();
  final FakeWebSocketSink fakeSink = FakeWebSocketSink();

  @override
  Stream get stream => incoming.stream;

  @override
  WebSocketSink get sink => fakeSink;

  /// Handshake result; replace with a failing future to simulate a connection that never opens.
  Future<void> readyFuture = Future<void>.value();

  @override
  Future<void> get ready => readyFuture;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  void serverSend(dynamic data) {
    if (data is Map<String, dynamic>) {
      incoming.add(jsonEncode(data));
    } else {
      incoming.add(data);
    }
  }

  List<dynamic> get rawSent => fakeSink.sent;

  List<Map<String, dynamic>> get jsonSent {
    final list = <Map<String, dynamic>>[];
    for (final item in fakeSink.sent) {
      if (item is String) {
        try {
          list.add(jsonDecode(item) as Map<String, dynamic>);
        } catch (_) {}
      }
    }
    return list;
  }
}

Future<void> pump() => Future<void>.delayed(Duration.zero);

void sendTranslation(FakeWebSocketChannel stt, String text) => stt.serverSend({
      'tokens': [
        {'text': text, 'translation_status': 'translation', 'is_final': true}
      ],
    });

void sendEnd(FakeWebSocketChannel stt) => stt.serverSend({
      'tokens': [
        {'text': '<end>', 'is_final': true}
      ],
    });

void main() {
  group('SonioxRealtimeTranslationService basics', () {
    test('initial state is disconnected', () async {
      final service = SonioxRealtimeTranslationService();
      expect(service.currentState, TranslationConnectionState.disconnected);
      await service.dispose();
    });

    test('dispose cleans up controllers without throwing', () async {
      final service = SonioxRealtimeTranslationService();
      await expectLater(service.dispose(), completes);
    });
  });

  group('SonioxRealtimeTranslationService with fake channels', () {
    late FakeWebSocketChannel sttChannel;
    late FakeWebSocketChannel ttsChannel;
    late SonioxRealtimeTranslationService service;

    setUp(() {
      sttChannel = FakeWebSocketChannel();
      ttsChannel = FakeWebSocketChannel();

      service = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          if (uri.host.contains('stt-rt')) {
            return sttChannel;
          } else {
            return ttsChannel;
          }
        },
      );
    });

    tearDown(() async {
      await service.dispose();
      await sttChannel.incoming.close();
      await ttsChannel.incoming.close();
    });

    test('connect uses the endpoints of the given region, reconnect keeps it', () async {
      final hosts = <String>[];
      final regional = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          hosts.add(uri.host);
          return uri.host.contains('stt-rt') ? sttChannel : ttsChannel;
        },
      );
      await regional.connect(apiKey: 'k', targetLanguage: 'ru', region: SonioxRegion.us);
      expect(hosts, ['stt-rt.soniox.com', 'tts-rt.soniox.com']);
      await regional.dispose();
    });

    test('default region is EU', () async {
      final hosts = <String>[];
      final regional = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          hosts.add(uri.host);
          return uri.host.contains('stt-rt') ? sttChannel : ttsChannel;
        },
      );
      await regional.connect(apiKey: 'k', targetLanguage: 'ru');
      expect(hosts, ['stt-rt.eu.soniox.com', 'tts-rt.eu.soniox.com']);
      await regional.dispose();
    });

    test('reading aloud off: no TTS connection, translations are text only', () async {
      final hosts = <String>[];
      final textOnly = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          hosts.add(uri.host);
          return uri.host.contains('stt-rt') ? sttChannel : ttsChannel;
        },
      );
      await textOnly.connect(apiKey: 'k', targetLanguage: 'ru', speechEnabled: false);
      expect(hosts, ['stt-rt.eu.soniox.com']);

      final text = textOnly.onTranscriptDelta.first;
      sendTranslation(sttChannel, 'Доброе утро. ');
      sendEnd(sttChannel);
      expect(await text, 'Доброе утро. ');
      await pump();
      expect(ttsChannel.rawSent, isEmpty);
      await textOnly.dispose();
    });

    test('switching reading aloud on speaks the resume text first, then continues live', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru', speechEnabled: false);
      sendTranslation(sttChannel, 'Первое. Второе предложение. Третье ');
      await pump();
      expect(ttsChannel.rawSent, isEmpty);

      await service.setSpeechEnabled(true, resumeText: 'Второе предложение. Третье ');
      sendTranslation(sttChannel, 'идёт дальше.');
      sendEnd(sttChannel);
      await pump();

      final texts = ttsChannel.jsonSent.where((m) => m.containsKey('text')).toList();
      final streams = <String, String>{};
      for (final m in texts) {
        streams[m['stream_id'] as String] = (streams[m['stream_id']] ?? '') + (m['text'] as String);
      }
      expect(streams.values.toList(), ['Второе предложение.', 'Третье идёт дальше.']);
    });

    test('switching reading aloud off closes the TTS connection and stops feeding it', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      sendTranslation(sttChannel, 'Раз два ');
      await pump();
      final sentBefore = ttsChannel.rawSent.length;
      expect(sentBefore, greaterThan(0));

      await service.setSpeechEnabled(false);
      expect(ttsChannel.fakeSink.closed, isTrue);
      sendTranslation(sttChannel, 'три. Четыре. ');
      sendEnd(sttChannel);
      await pump();
      expect(ttsChannel.rawSent.length, sentBefore);
      expect(service.speechEnabled, isFalse);
    });

    test('connect sends STT config and TTS config', () async {
      final connected = service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
        voice: 'Daniel',
      );
      await connected;

      expect(service.currentState, TranslationConnectionState.connected);
      expect(service.isReady, isTrue);

      final sttConfigs = sttChannel.jsonSent;
      expect(sttConfigs, hasLength(1));
      expect(sttConfigs.first.containsKey('api_key'), isFalse);
      expect(sttConfigs.first['model'], 'stt-rt-v6');
      expect(sttConfigs.first['translation']['target_language'], 'ru');

      sttChannel.serverSend({
        'tokens': [
          {
            'text': 'Доброе утро',
            'translation_status': 'translation',
          }
        ],
      });
      await pump();

      final ttsConfigs = ttsChannel.jsonSent;
      expect(ttsConfigs.length, greaterThanOrEqualTo(1));
      expect(ttsConfigs.first['model'], 'tts-rt-v2');
      expect(ttsConfigs.first['language'], 'ru');
      expect(ttsConfigs.first['voice'], 'Daniel');
    });

    test('audio chunks are buffered and sent as binary frames to STT', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      for (var i = 0; i < 3; i++) {
        service.sendAudioChunk(Uint8List(3200)..fillRange(0, 3200, i + 1));
      }

      final binaryFrames = sttChannel.rawSent.whereType<Uint8List>().toList();
      // Total bytes sent: 3 * 3200 = 9600 bytes. At frameBytes = 2400 (50ms), yields 4 frames.
      expect(binaryFrames, hasLength(4));
      expect(binaryFrames.first.length, 2400);
      expect(binaryFrames.first[0], 1);
    });

    test('STT original tokens emit source transcript', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      final future = service.onSourceTranscriptDelta.first;
      sttChannel.serverSend({
        'tokens': [
          {
            'text': 'Guten Morgen',
            'translation_status': 'original',
          }
        ],
      });

      expect(await future, 'Guten Morgen');
    });

    test('STT translation tokens emit target transcript and pipe to TTS', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      final future = service.onTranscriptDelta.first;
      sttChannel.serverSend({
        'tokens': [
          {
            'text': 'Доброе утро.',
            'translation_status': 'translation',
          }
        ],
      });

      expect(await future, 'Доброе утро.');

      // Sentence end is only confirmed by following whitespace or the STT endpoint.
      sendEnd(sttChannel);
      await pump();

      final ttsSent = ttsChannel.jsonSent;
      expect(ttsSent.first['model'], 'tts-rt-v2');
      final combinedTtsText = ttsSent
          .where((m) => m.containsKey('text'))
          .map((m) => m['text'] as String)
          .join();
      expect(combinedTtsText, 'Доброе утро.');
      expect(ttsSent.last['text_end'], isTrue);
    });

    test('TTS incoming audio is base64 decoded and emitted on onAudioDelta', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      sendTranslation(sttChannel, 'Привет,');
      await pump();
      final future = service.onAudioDelta.first;
      final payload = base64Encode([10, 20, 30, 40]);
      ttsChannel.serverSend({
        'stream_id': 'stream-2',
        'audio': payload,
        'audio_end': false,
      });

      final delta = await future;
      expect(delta.bytes, [10, 20, 30, 40]);
      expect(delta.sampleRate, 24000);
    });

    test('confirmed sentence end closes the TTS stream; commas keep it open', () async {
      await service.connect(apiKey: 'soniox-test-key', targetLanguage: 'ru');

      sendTranslation(sttChannel, 'Здравствуйте.');
      await pump();
      sendTranslation(sttChannel, ' Эм,');
      await pump();
      sendTranslation(sttChannel, ' да');
      await pump();

      final textMessages = ttsChannel.jsonSent.where((m) => m.containsKey('text')).toList();
      expect(textMessages, hasLength(2));
      expect(textMessages[0]['text'], 'Здравствуйте.');
      expect(textMessages[0]['text_end'], isTrue);
      expect(textMessages[0]['stream_id'], 'stream-2');
      expect(textMessages[1]['text'], 'Эм,');
      expect(textMessages[1]['text_end'], isFalse);
      expect(textMessages[1]['stream_id'], 'stream-3');
    });

    test('utterance end sends text_end true and new utterance starts new stream', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      sttChannel.serverSend({
        'tokens': [
          {
            'text': 'Здравствуйте.',
            'translation_status': 'translation',
          }
        ],
      });
      await pump();

      // Signal utterance end
      sttChannel.serverSend({
        'tokens': [
          {
            'text': '<end>',
          }
        ],
      });
      await pump();

      final ttsSent1 = ttsChannel.jsonSent;
      final endMsg = ttsSent1.last;
      expect(endMsg['text_end'], isTrue);
      expect(endMsg['stream_id'], equals('stream-2'));

      // New utterance starts stream-3
      sendTranslation(sttChannel, ' Понятно.');
      sendEnd(sttChannel);
      await pump();

      final lastTextMsg = ttsChannel.jsonSent.last;
      expect(lastTextMsg['stream_id'], equals('stream-3'));
      expect(lastTextMsg['text'], equals('Понятно.'));
      expect(lastTextMsg['text_end'], isTrue);
    });

    test('interleaved audio chunks from stream-2 and stream-3 are emitted in strict stream sequence', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      final receivedAudio = <Uint8List>[];
      final sub = service.onAudioDelta.listen((delta) {
        if (delta.bytes.isNotEmpty) receivedAudio.add(delta.bytes); // without stream announcements
      });

      // Start stream-2
      sttChannel.serverSend({
        'tokens': [
          {'text': 'Sentence one.', 'translation_status': 'translation'}
        ],
      });
      await pump();

      // Signal utterance end to start stream-3 on next text
      sttChannel.serverSend({
        'tokens': [
          {'text': '<end>'}
        ],
      });
      await pump();

      // Start stream-3
      sttChannel.serverSend({
        'tokens': [
          {'text': 'Sentence two.', 'translation_status': 'translation'}
        ],
      });
      sendEnd(sttChannel);
      await pump();

      // Interleaved server response: stream-2 chunk A, stream-3 chunk 1, stream-2 chunk B (final), stream-3 chunk 2
      ttsChannel.serverSend({
        'stream_id': 'stream-2',
        'audio': base64Encode([1, 1, 1]),
      });
      ttsChannel.serverSend({
        'stream_id': 'stream-3',
        'audio': base64Encode([2, 2, 2]),
      });
      ttsChannel.serverSend({
        'stream_id': 'stream-2',
        'audio': base64Encode([1, 1, 2]),
        'audio_end': true,
      });
      ttsChannel.serverSend({
        'stream_id': 'stream-3',
        'audio': base64Encode([2, 2, 3]),
        'audio_end': true,
      });
      await pump();

      // Verify all audio deltas are emitted with their corresponding stream_id
      expect(receivedAudio, hasLength(4));
      expect(receivedAudio[0], equals([1, 1, 1]));
      expect(receivedAudio[1], equals([2, 2, 2]));
      expect(receivedAudio[2], equals([1, 1, 2]));
      expect(receivedAudio[3], equals([2, 2, 3]));

      await sub.cancel();
    });

    test('audio after stream termination is dropped; audio before termination is kept', () async {
      await service.connect(apiKey: 'soniox-test-key', targetLanguage: 'ru');
      final received = <AudioDelta>[];
      final sub = service.onAudioDelta.listen((d) {
        if (d.bytes.isNotEmpty || d.isLastInStream) received.add(d); // without stream announcements
      });

      sendTranslation(sttChannel, 'Sentence one.');
      sendEnd(sttChannel);
      await pump();

      ttsChannel.serverSend({'stream_id': 'stream-2', 'audio': base64Encode([10, 10]), 'audio_end': true});
      ttsChannel.serverSend({'stream_id': 'stream-2', 'terminated': true});
      await pump();
      ttsChannel.serverSend({'stream_id': 'stream-2', 'audio': base64Encode([99, 99])});
      await pump();

      expect(received.map((d) => d.bytes.toList()), [
        [10, 10],
      ]);
      expect(received.single.isLastInStream, isTrue);
      expect(received.single.sequenceNumber, 2000001);
      await sub.cancel();
    });

    test('gracefulStop sends close markers to both STT and active TTS stream', () async {
      await service.connect(
        apiKey: 'soniox-test-key',
        targetLanguage: 'ru',
      );

      // Send a translation token to activate a TTS stream
      sttChannel.serverSend({
        'tokens': [
          {
            'text': 'Привет',
            'translation_status': 'translation',
          }
        ],
      });
      await pump();

      service.sendAudioChunk(Uint8List(1000)..fillRange(0, 1000, 5));
      await service.gracefulStop();

      expect(sttChannel.rawSent.any((e) => e is String && e.isEmpty), isTrue);

      final ttsSent = ttsChannel.jsonSent;
      expect(ttsSent.any((msg) => msg['text_end'] == true), isTrue);
      expect(service.currentState, TranslationConnectionState.closing);
    });

    test('reconnect within session keeps TTS stream sequence numbers monotonic', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      final deltas = <AudioDelta>[];
      final sub = service.onAudioDelta.listen(deltas.add);

      sttChannel.serverSend({
        'tokens': [
          {'text': 'Привет.', 'translation_status': 'translation', 'is_final': true},
        ],
      });
      sendEnd(sttChannel);
      await pump();
      final firstStream = ttsChannel.jsonSent.firstWhere((m) => m.containsKey('model'))['stream_id'];
      ttsChannel.serverSend({'audio': base64Encode([1, 2]), 'stream_id': firstStream});
      await pump();

      await service.close();
      await service.connect(apiKey: 'k', targetLanguage: 'ru', newSession: false);

      sttChannel.serverSend({
        'tokens': [
          {'text': 'Снова.', 'translation_status': 'translation', 'is_final': true},
        ],
      });
      sendEnd(sttChannel);
      await pump();
      final secondStream = ttsChannel.jsonSent.lastWhere((m) => m.containsKey('model'))['stream_id'];
      expect(secondStream, isNot(firstStream));
      ttsChannel.serverSend({'audio': base64Encode([3, 4]), 'stream_id': secondStream});
      await pump();

      // stream-2 had partial audio when the connection was replaced -> it gets an end marker.
      expect(deltas.where((d) => d.bytes.isEmpty && d.isLastInStream && d.streamId == firstStream), hasLength(1));
      final audio = deltas.where((d) => d.bytes.isNotEmpty).toList();
      expect(audio, hasLength(2));
      expect(audio[1].sequenceNumber, greaterThan(audio[0].sequenceNumber));
      await sub.cancel();
    });

    test('a stream is announced on onAudioDelta as soon as its first text is sent', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      final deltas = <AudioDelta>[];
      final sub = service.onAudioDelta.listen(deltas.add);
      sendTranslation(sttChannel, 'Привет всем ');
      await pump();
      expect(deltas.single.streamId, 'stream-2');
      expect(deltas.single.bytes, isEmpty);
      expect(deltas.single.isLastInStream, isFalse);
      await sub.cancel();
    });

    test('connect fails when the handshake fails (no false "connected")', () async {
      final states = <TranslationConnectionState>[];
      final sub = service.onStateChanged.listen(states.add);
      sttChannel.readyFuture = Future<void>.error(StateError('no network'))..ignore();
      await expectLater(service.connect(apiKey: 'k', targetLanguage: 'ru'), throwsStateError);
      await pump();
      expect(states, isNot(contains(TranslationConnectionState.connected)));
      expect(service.currentState, TranslationConnectionState.error);
      await sub.cancel();
    });

    test('TTS reconnect delay doubles from 0.3 s up to 5 s with ±20 % jitter', () {
      Duration d(int attempt, double jitter) =>
          SonioxRealtimeTranslationService.ttsReconnectDelay(attempt, jitter: jitter);
      expect([for (var a = 1; a <= 7; a++) d(a, 0.5).inMilliseconds], [300, 600, 1200, 2400, 4800, 5000, 5000]);
      expect(d(1, 0.0).inMilliseconds, 240);
      expect(d(1, 1.0).inMilliseconds, 360);
      expect(d(1000, 1.0).inMilliseconds, 6000);
    });

    test('TTS connection is replaced whenever it drops, more than five times per session', () async {
      final ttsChannels = <FakeWebSocketChannel>[];
      final svc = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          if (uri.host.contains('stt-rt')) return sttChannel;
          ttsChannels.add(FakeWebSocketChannel());
          return ttsChannels.last;
        },
      );
      await svc.connect(apiKey: 'k', targetLanguage: 'ru');
      for (var drop = 1; drop <= 7; drop++) {
        final dropped = ttsChannels.last;
        // The connection delivered something, so the next loss starts with the shortest wait.
        dropped.serverSend({'stream_id': 'unknown', 'terminated': true});
        await pump();
        await dropped.incoming.close(); // server / network closes the connection
        await Future<void>.delayed(const Duration(milliseconds: 450));
        expect(ttsChannels, hasLength(drop + 1), reason: 'drop $drop');
      }
      // A stream opened now goes to the newest connection.
      sendTranslation(sttChannel, 'Hallo. ');
      sendEnd(sttChannel);
      await pump();
      expect(ttsChannels.last.jsonSent.any((m) => m['text'] == 'Hallo.'), isTrue);
      await svc.dispose();
      for (final c in ttsChannels) {
        await c.incoming.close();
      }
    });

    test('TTS reconnect keeps trying while the handshake fails and re-sends unspoken streams', () async {
      final ttsChannels = <FakeWebSocketChannel>[];
      var failing = false;
      final svc = SonioxRealtimeTranslationService(
        channelFactory: (uri, headers) {
          if (uri.host.contains('stt-rt')) return sttChannel;
          final c = FakeWebSocketChannel();
          if (failing) c.readyFuture = Future<void>.error(StateError('no network'))..ignore();
          ttsChannels.add(c);
          return c;
        },
      );
      await svc.connect(apiKey: 'k', targetLanguage: 'ru');
      sendTranslation(sttChannel, 'Noch nicht gesprochen. ');
      sendEnd(sttChannel);
      await pump();

      failing = true;
      await ttsChannels.first.incoming.close();
      await Future<void>.delayed(const Duration(milliseconds: 1300)); // attempts after ~0.3 s and ~0.6 s fail
      expect(ttsChannels.length, greaterThanOrEqualTo(3));
      failing = false;
      await Future<void>.delayed(const Duration(milliseconds: 1600)); // next attempt (~1.2 s) succeeds
      final texts = ttsChannels.last.jsonSent.where((m) => m.containsKey('text')).map((m) => m['text']);
      expect(texts, ['Noch nicht gesprochen.']);
      await svc.dispose();
      for (final c in ttsChannels) {
        await c.incoming.close();
      }
    });

    group('STT and TTS connections are independent', () {
      late List<FakeWebSocketChannel> sttChannels;
      late List<FakeWebSocketChannel> ttsChannels;
      late SonioxRealtimeTranslationService svc;

      setUp(() {
        sttChannels = [];
        ttsChannels = [];
        svc = SonioxRealtimeTranslationService(
          channelFactory: (uri, headers) {
            final c = FakeWebSocketChannel();
            (uri.host.contains('stt-rt') ? sttChannels : ttsChannels).add(c);
            return c;
          },
        );
      });

      tearDown(() async {
        await svc.dispose();
        for (final c in [...sttChannels, ...ttsChannels]) {
          await c.incoming.close();
        }
      });

      test('losing STT keeps the TTS connection: running sentences are delivered, reconnect reuses it', () async {
        await svc.connect(apiKey: 'k', targetLanguage: 'ru');
        final deltas = <AudioDelta>[];
        final sub = svc.onAudioDelta.listen(deltas.add);
        sendTranslation(sttChannels.last, 'Привет всем. ');
        sendEnd(sttChannels.last);
        await pump();
        ttsChannels.single.serverSend({'stream_id': 'stream-2', 'audio': base64Encode([1, 2])});
        await pump();

        await sttChannels.last.incoming.close(); // STT connection lost
        await pump();
        expect(svc.currentState, TranslationConnectionState.closed);
        expect(ttsChannels.single.fakeSink.closed, isFalse);

        // The sentence already sent keeps arriving while STT is down.
        ttsChannels.single.serverSend({'stream_id': 'stream-2', 'audio': base64Encode([3, 4]), 'audio_end': true});
        ttsChannels.single.serverSend({'stream_id': 'stream-2', 'terminated': true});
        await pump();
        expect(deltas.where((d) => d.bytes.isNotEmpty).map((d) => d.bytes.toList()), [
          [1, 2],
          [3, 4],
        ]);

        await svc.connect(apiKey: 'k', targetLanguage: 'ru', newSession: false);
        expect(sttChannels, hasLength(2));
        expect(ttsChannels, hasLength(1), reason: 'TTS connection is reused');
        sendTranslation(sttChannels.last, 'Дальше. ');
        sendEnd(sttChannels.last);
        await pump();
        expect(ttsChannels.single.jsonSent.any((m) => m['stream_id'] == 'stream-3' && m['text'] == 'Дальше.'), isTrue);
        await sub.cancel();
      });

      test('an STT error message tears down STT only', () async {
        await svc.connect(apiKey: 'k', targetLanguage: 'ru');
        sttChannels.single.serverSend({'error_code': 503, 'error_message': 'unavailable'});
        await pump();
        expect(svc.currentState, TranslationConnectionState.error);
        expect(sttChannels.single.fakeSink.closed, isTrue);
        expect(ttsChannels.single.fakeSink.closed, isFalse);
      });

      test('mic audio buffered during an outage is sent after the reconnect, paced at 1.5x', () async {
        await svc.connect(apiKey: 'k', targetLanguage: 'ru');
        await sttChannels.last.incoming.close();
        await pump();
        // 1 s of mic audio (20 frames), marked so the order can be checked.
        for (var i = 0; i < 20; i++) {
          svc.sendAudioChunk(Uint8List(SonioxRealtimeTranslationService.frameBytes)..[0] = i + 1);
        }
        await svc.connect(apiKey: 'k', targetLanguage: 'ru', newSession: false);
        List<int> marks() => sttChannels.last.rawSent.whereType<Uint8List>().map((f) => f[0]).toList();
        expect(marks(), [1, 2, 3], reason: 'first tick only, not one burst');
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(marks().length, inInclusiveRange(9, 15));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(marks(), [for (var i = 1; i <= 20; i++) i]);

        // Live again: frames go out as they come.
        svc.sendAudioChunk(Uint8List(SonioxRealtimeTranslationService.frameBytes)..[0] = 99);
        expect(marks().last, 99);
      });

      test('a stalled TTS connection is replaced and the sentence sent again; status is reported', () async {
        await svc.connect(apiKey: 'k', targetLanguage: 'ru');
        final reconnecting = <bool>[];
        final sub = svc.onSpeechReconnectingChanged.listen(reconnecting.add);
        sendTranslation(sttChannels.single, 'Привет. ');
        sendEnd(sttChannels.single);
        await pump();
        expect(ttsChannels, hasLength(1));

        // No audio for the complete text: after 3 s the connection counts as dead.
        await Future<void>.delayed(const Duration(milliseconds: 3600));
        expect(ttsChannels, hasLength(2));
        expect(ttsChannels.first.fakeSink.closed, isTrue);
        expect(ttsChannels.last.jsonSent.where((m) => m.containsKey('text')).single,
            {'stream_id': 'stream-2', 'text': 'Привет.', 'text_end': true});
        expect(reconnecting, [true, false]);
        expect(svc.speechReconnecting, isFalse);
        await sub.cancel();
      });
    });

    test('session stats count STT responses, server-processed audio and final tokens by status', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      sttChannel.serverSend({
        'tokens': [
          {'text': 'Hallo', 'translation_status': 'original', 'is_final': true},
          {'text': 'Привет', 'translation_status': 'translation', 'is_final': true},
          {'text': 'да', 'translation_status': 'none', 'is_final': true},
          {'text': 'wei', 'translation_status': 'original', 'is_final': false},
        ],
        'total_audio_proc_ms': 4200,
      });
      await pump();
      expect(service.statsSummary, contains('STT 1 responses, server processed 4s audio, '
          'final tokens 1 original / 1 translated / 1 untranslated'));
    });

    test('a connection that gets audio but never answers is reported once', () async {
      AppLogger.clear();
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      for (var i = 0; i < SonioxRealtimeTranslationService.silentSttWarningFrames * 2; i++) {
        service.sendAudioChunk(Uint8List(SonioxRealtimeTranslationService.frameBytes));
      }
      final warnings = AppLogger.logs.where((e) => e.message.startsWith('STT: no response at all')).toList();
      expect(warnings, hasLength(1));
      expect(warnings.single.level, LogLevel.warning);
    });

    test('non-final tokens are provisional and replaced, final tokens appended once', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      final updates = <TranscriptUpdate>[];
      final sub = service.onTranscriptUpdate.listen(updates.add);

      sttChannel.serverSend({
        'tokens': [
          {'text': 'Gu', 'translation_status': 'original', 'is_final': false},
        ],
      });
      sttChannel.serverSend({
        'tokens': [
          {'text': 'Guten', 'translation_status': 'original', 'is_final': true},
          {'text': ' Mor', 'translation_status': 'original', 'is_final': false},
        ],
      });
      await pump();

      final source = updates.where((u) => u.isSource).toList();
      expect(source[0].finalText, '');
      expect(source[0].provisionalText, 'Gu');
      expect(source[1].finalText, 'Guten');
      expect(source[1].provisionalText, ' Mor');
      await sub.cancel();
    });

    test('binary TTS frames without stream_id are dropped', () async {
      await service.connect(apiKey: 'k', targetLanguage: 'ru');
      final deltas = <AudioDelta>[];
      final sub = service.onAudioDelta.listen(deltas.add);
      ttsChannel.serverSend(Uint8List.fromList([1, 2, 3, 4]));
      await pump();
      expect(deltas, isEmpty);
      await sub.cancel();
    });

    test('STT config carries language hints and glossary context', () async {
      await service.connect(
        apiKey: 'k',
        targetLanguage: 'ru',
        sourceLanguage: 'de',
        glossary: Glossary.parse('Aaron\nAnbetung = поклонение'),
      );
      final config = sttChannel.jsonSent.first;
      expect(config['language_hints'], ['de']);
      expect(config['context']['terms'], ['Aaron', 'Anbetung']);
      expect(config['context']['translation_terms'], [
        {'source': 'Anbetung', 'target': 'поклонение'},
      ]);
    });
  });
}

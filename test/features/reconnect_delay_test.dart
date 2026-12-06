import 'package:flutter_test/flutter_test.dart';
import 'package:auditorium/features/translation/translation_provider.dart';

void main() {
  test('session reconnect waits grow 1, 2, 4, 8 s and then stay at 15 s', () {
    expect(
      [for (var a = 1; a <= TranslationProvider.maxReconnectAttempts; a++) TranslationProvider.reconnectDelay(a).inSeconds],
      [1, 2, 4, 8, 15, 15, 15, 15],
    );
  });
}

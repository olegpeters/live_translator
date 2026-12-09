import 'package:flutter_test/flutter_test.dart';
import 'package:auditorium/core/platform/android_platform.dart';

void main() {
  test('foreground service status reads well in the log', () {
    expect(const ForegroundServiceStatus(state: 'running').toString(), 'foreground service running');
    expect(
      const ForegroundServiceStatus(state: 'running', notificationsEnabled: false).toString(),
      'foreground service running, notification hidden (app notifications off)',
    );
    expect(
      const ForegroundServiceStatus(state: 'running', channelEnabled: false).hiddenReason,
      'notification hidden (channel notifications off)',
    );
    expect(
      const ForegroundServiceStatus(state: 'failed', error: 'SecurityException: not allowed').toString(),
      'foreground service failed (SecurityException: not allowed)',
    );
  });
}

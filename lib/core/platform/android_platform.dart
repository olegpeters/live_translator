import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../logging/app_logger.dart';

/// State of `TranslationForegroundService`, which keeps the app alive in the background.
class ForegroundServiceStatus {
  /// "stopped", "starting", "running" or "failed".
  final String state;

  /// Why Android refused the service (state "failed").
  final String? error;

  /// Notifications of the app / of the service's channel allowed. If not, the service may run
  /// without a visible notification.
  final bool notificationsEnabled;
  final bool channelEnabled;

  const ForegroundServiceStatus({
    required this.state,
    this.error,
    this.notificationsEnabled = true,
    this.channelEnabled = true,
  });

  bool get running => state == 'running';
  bool get notificationVisible => notificationsEnabled && channelEnabled;

  /// Why the notification is not shown, or null.
  String? get hiddenReason => notificationVisible
      ? null
      : 'notification hidden (${notificationsEnabled ? 'channel' : 'app'} notifications off)';

  @override
  String toString() => 'foreground service $state${error != null ? ' ($error)' : ''}'
      '${running && hiddenReason != null ? ', $hiddenReason' : ''}';
}

/// Android-only platform helpers (no-ops elsewhere).
class AndroidPlatform {
  static const _channel = MethodChannel('auditorium/platform');

  static bool get isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Keeps mic capture alive in the background (foreground service of type microphone).
  static Future<void> startForegroundService() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('startForegroundService');
    } catch (e) {
      AppLogger.warning('Foreground service could not be started: $e', tag: 'AndroidPlatform');
    }
  }

  /// State of the foreground service and its notification, for the log. Null where unknown
  /// (not Android, or the platform call failed).
  static Future<ForegroundServiceStatus?> foregroundServiceStatus() async {
    if (!isAndroid) return null;
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>('foregroundServiceStatus');
      if (map == null) return null;
      return ForegroundServiceStatus(
        state: map['state'] as String? ?? 'unknown',
        error: map['error'] as String?,
        notificationsEnabled: map['notificationsEnabled'] as bool? ?? true,
        channelEnabled: map['channelEnabled'] as bool? ?? true,
      );
    } catch (_) {
      return null;
    }
  }

  /// Waits until the service has left "starting" (it starts asynchronously), at most [timeout].
  static Future<ForegroundServiceStatus?> foregroundServiceStatusAfterStart({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final status = await foregroundServiceStatus();
      if (status == null || status.state != 'starting' || DateTime.now().isAfter(deadline)) return status;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static Future<void> stopForegroundService() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('stopForegroundService');
    } catch (_) {}
  }

  /// True if wired / USB / Bluetooth headphones are connected as audio output.
  static Future<bool> isHeadphoneConnected() async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isHeadphoneConnected') ?? false;
    } catch (_) {
      return false;
    }
  }
}

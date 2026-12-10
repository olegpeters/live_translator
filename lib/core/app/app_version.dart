import 'package:package_info_plus/package_info_plus.dart';

/// Version of the running build, for the log and the settings screen.
///
/// Version name and build number come from the platform (pubspec `version`, overridden by
/// `flutter build --build-name/--build-number`, see `tool/build_release.sh`); the commit is
/// passed as `--dart-define=GIT_SHA=…` and is missing in IDE runs.
class AppVersion {
  static const String gitSha = String.fromEnvironment('GIT_SHA');

  static String _version = '?';
  static String _buildNumber = '?';

  static String get version => _version;
  static String get buildNumber => _buildNumber;

  /// "1.1.0 (74, a1b2c3d)", or "1.1.0 (74, dev)" without commit.
  static String get label => format(_version, _buildNumber, gitSha);

  static String format(String version, String buildNumber, String gitSha) =>
      '$version ($buildNumber, ${gitSha.isEmpty ? 'dev' : gitSha})';

  static Future<void> load() async {
    try {
      final info = await PackageInfo.fromPlatform();
      _version = info.version;
      _buildNumber = info.buildNumber;
    } catch (_) {
      // unknown platform / tests: keep "?"
    }
  }
}

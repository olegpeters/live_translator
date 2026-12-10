import 'package:auditorium/core/app/app_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('version label shows build number and commit, "dev" without commit', () {
    expect(AppVersion.format('1.1.0', '74', 'a1b2c3d'), '1.1.0 (74, a1b2c3d)');
    expect(AppVersion.format('1.1.0', '74', ''), '1.1.0 (74, dev)');
  });
}

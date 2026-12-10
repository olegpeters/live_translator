#!/usr/bin/env bash
# Builds a release with the build number and commit embedded.
#
#   tool/build_release.sh                 # appbundle (Play Store)
#   tool/build_release.sh apk             # any `flutter build` target
#   tool/build_release.sh apk --debug     # further arguments go to flutter build
#
# Build number = number of commits on HEAD (always increasing, as Play requires for the
# versionCode). Version name = `version` in pubspec.yaml. The commit (short hash, "-dirty" with
# uncommitted changes) is shown in the settings and in every exported log.
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:-appbundle}"
shift || true

build_number="$(git rev-list --count HEAD)"
git_sha="$(git rev-parse --short HEAD)"
if ! git diff --quiet HEAD --; then
  git_sha="${git_sha}-dirty"
fi
version="$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)"

echo "Building $target $version ($build_number, $git_sha)"
flutter build "$target" \
  --build-number="$build_number" \
  --dart-define=GIT_SHA="$git_sha" \
  "$@"

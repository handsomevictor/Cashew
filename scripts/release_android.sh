#!/bin/bash
# Builds a signed arm64 release APK and publishes it as a GitHub Release of this
# fork. The in-app "Check for updates" button (About page) installs from there.
#
#   scripts/release_android.sh               build and publish
#   scripts/release_android.sh --build-only  build, do not publish
#
# The release tag is "build-<versionCode>". The versionCode defaults to the UTC
# date and hour (YYMMDDHH) so it always increases; set BUILD_NUMBER to override.
#
# Requires: fvm and gh on PATH, and budget/android/key.properties pointing at
# the release keystore (both are gitignored and must never be committed).
set -euo pipefail

PUBLISH=1
[ "${1:-}" = "--build-only" ] && PUBLISH=0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/budget"

[ -f android/key.properties ] || { echo "Missing budget/android/key.properties (release signing)"; exit 1; }

BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%y%m%d%H)}"
VERSION="$(sed -n -E 's/^version: *([^+ ]+).*/\1/p' pubspec.yaml)"
TAG="build-$BUILD_NUMBER"
APK_NAME="cashew-$VERSION-$BUILD_NUMBER-arm64-v8a.apk"

if [ "$PUBLISH" = 1 ]; then
  # Publish to the fork (origin), never to the upstream project.
  REPO="$(git remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')"
  case "$REPO" in
    jameskokoska/*) echo "origin points at upstream ($REPO); refusing to publish"; exit 1 ;;
  esac
  [ -z "$(git status --porcelain)" ] || { echo "Working tree has uncommitted changes; commit first"; exit 1; }
  [ -n "$(git branch -r --contains HEAD)" ] || { echo "HEAD is not pushed; push first"; exit 1; }
  if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "Release $TAG already exists; set BUILD_NUMBER to a higher number"; exit 1
  fi
fi

fvm flutter build apk --release --target-platform android-arm64 --build-number "$BUILD_NUMBER"

mkdir -p build/release
cp build/app/outputs/flutter-apk/app-release.apk "build/release/$APK_NAME"
echo "Built budget/build/release/$APK_NAME"

if [ "$PUBLISH" = 1 ]; then
  gh release create "$TAG" "build/release/$APK_NAME" \
    --repo "$REPO" \
    --target "$(git rev-parse HEAD)" \
    --title "Cashew $VERSION (build $BUILD_NUMBER)" \
    --notes "${RELEASE_NOTES:-Android arm64 build $BUILD_NUMBER.}"
  echo "Published $TAG to $REPO"
fi

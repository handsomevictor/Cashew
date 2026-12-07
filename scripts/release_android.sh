#!/bin/bash
# Builds a signed arm64 release APK and publishes it as a GitHub Release of this
# fork. The in-app "Check for updates" button (About page) installs from there.
#
#   scripts/release_android.sh               build and publish
#   scripts/release_android.sh --build-only  build, do not publish
#
# Why the build runs in a separate directory:
#   Flutter writes the absolute path of the project into every release binary.
#   Building inside a home directory would publish the local user name, so the
#   committed source is checked out as a git worktree at a neutral path
#   (BUILD_DIR, default /Users/Shared/cashew-build) and built there. The APK is
#   scanned afterwards and the script stops if it still contains the user name.
#
# Versioning:
#   The release tag is "build-<versionCode>". The versionCode defaults to the
#   UTC date and hour (YYMMDDHH) so it always increases; set BUILD_NUMBER to
#   override. The app offers an update when this number is higher than its own.
#
# Requires: fvm and gh on PATH, and budget/android/key.properties plus the
# keystore it names (both gitignored; never commit them). They stay where they
# are: the build directory only gets symlinks to them.
#
# If the Flutter toolchain runs with a redirected HOME, export REAL_HOME with
# the real home directory so gh can still find its login.
set -euo pipefail

gh_cli() { HOME="${REAL_HOME:-$HOME}" gh "$@"; }

PUBLISH=1
[ "${1:-}" = "--build-only" ] && PUBLISH=0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-/Users/Shared/cashew-build}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%y%m%d%H)}"
TAG="build-$BUILD_NUMBER"

cd "$ROOT"
KEY_PROPERTIES="$ROOT/budget/android/key.properties"
[ -f "$KEY_PROPERTIES" ] || { echo "Missing budget/android/key.properties (release signing)"; exit 1; }
STORE_FILE="$(sed -n -E 's/^storeFile=(.*)$/\1/p' "$KEY_PROPERTIES")"
KEYSTORE="$ROOT/budget/android/app/$STORE_FILE"
[ -f "$KEYSTORE" ] || { echo "Missing keystore budget/android/app/$STORE_FILE"; exit 1; }

# Only committed source is built, so the release always matches a commit.
[ -z "$(git status --porcelain)" ] || { echo "Working tree has uncommitted changes; commit first"; exit 1; }
COMMIT="$(git rev-parse HEAD)"

if [ "$PUBLISH" = 1 ]; then
  # Publish to the fork (origin), never to the upstream project.
  REPO="$(git remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')"
  case "$REPO" in
    jameskokoska/*) echo "origin points at upstream ($REPO); refusing to publish"; exit 1 ;;
  esac
  [ -n "$(git branch -r --contains "$COMMIT")" ] || { echo "HEAD is not pushed; push first"; exit 1; }
  if gh_cli release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "Release $TAG already exists; set BUILD_NUMBER to a higher number"; exit 1
  fi
fi

# Check the commit out at the neutral path.
if [ -e "$BUILD_DIR/.git" ]; then
  git -C "$BUILD_DIR" checkout --quiet --detach "$COMMIT"
else
  mkdir -p "$(dirname "$BUILD_DIR")"
  git worktree add --quiet --detach "$BUILD_DIR" "$COMMIT"
  chmod 700 "$BUILD_DIR"
fi
ln -sf "$KEY_PROPERTIES" "$BUILD_DIR/budget/android/key.properties"
ln -sf "$KEYSTORE" "$BUILD_DIR/budget/android/app/$STORE_FILE"

cd "$BUILD_DIR/budget"
VERSION="$(sed -n -E 's/^version: *([^+ ]+).*/\1/p' pubspec.yaml)"
APK_NAME="cashew-$VERSION-$BUILD_NUMBER-arm64-v8a.apk"

fvm flutter build apk --release --target-platform android-arm64 --build-number "$BUILD_NUMBER"

mkdir -p build/release
APK="$BUILD_DIR/budget/build/release/$APK_NAME"
cp build/app/outputs/flutter-apk/app-release.apk "$APK"

# Nothing from the local account may end up in a published binary.
SCAN_DIR="$(mktemp -d "$BUILD_DIR/budget/build/scan.XXXXXX")"
unzip -q -o "$APK" -d "$SCAN_DIR"
LEAKS="$(grep -r -a -l -e "/Users/$(id -un)/" -e "/home/$(id -un)/" "$SCAN_DIR" || true)"
rm -rf "$SCAN_DIR"
if [ -n "$LEAKS" ]; then
  echo "The APK contains the local user's home path; not publishing:"; echo "$LEAKS" | sed "s#$SCAN_DIR/#  #"
  exit 1
fi
echo "Built $APK"

if [ "$PUBLISH" = 1 ]; then
  gh_cli release create "$TAG" "$APK" \
    --repo "$REPO" \
    --target "$COMMIT" \
    --title "Cashew $VERSION (build $BUILD_NUMBER)" \
    --notes "${RELEASE_NOTES:-Unofficial personal build of this fork (Android arm64, build $BUILD_NUMBER). Not the official Cashew release.}"
  echo "Published $TAG to $REPO"
fi

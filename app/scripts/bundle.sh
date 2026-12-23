#!/bin/bash
# Builds the SwiftPM executable and wraps it into an app.
# Usage: scripts/bundle.sh [debug|release|test]
#   release, debug: build/Earshot.app, the one to install.
#   test: build/test/Earshot.app, which also has the test commands (--tap-test=…). Anything
#   running on this Mac could use those to read other apps' windows: never
#   install it, and delete it when you're done (scripts/bundle.sh clean-test).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="build/Earshot.app"
FLAGS=()
case "$CONFIG" in
  clean-test) rm -rf build/test .build/test-commands; echo "Removed the test build"; exit ;;
  test) CONFIG=release; APP="build/test/Earshot.app"; FLAGS=(-Xswiftc -DTEST_COMMANDS --scratch-path .build/test-commands) ;;
esac
swift build -c "$CONFIG" ${FLAGS[@]+"${FLAGS[@]}"}
BIN_DIR="$(swift build -c "$CONFIG" ${FLAGS[@]+"${FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Earshot" "$APP/Contents/MacOS/Earshot"
cp Support/Info.plist "$APP/Contents/Info.plist"
[ -f Support/AppIcon.icns ] && cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# SIGN_IDENTITY (e.g. an "Apple Development: …" certificate) keeps the signature
# stable across builds, so Accessibility / Screen Recording grants survive rebuilds.
# Without it the app is ad-hoc signed.
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built $APP"

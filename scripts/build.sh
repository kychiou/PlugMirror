#!/bin/bash
# Builds build/PlugMirror.app and signs it ad hoc (no Apple developer account needed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
cd "$ROOT"
swift build -c "$CONFIG" --arch arm64
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
APP="$ROOT/build/PlugMirror.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/PlugMirror" "$APP/Contents/MacOS/PlugMirror"
# SwiftPM records the deployment target as the SDK version too. macOS picks some behaviour
# (for example, the system appearance the app gets) by the SDK an app was built with, so record the real one,
# as an Xcode build would: minimum macOS from Info.plist, SDK from the installed Xcode.
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/Support/Info.plist")"
vtool -set-build-version macos "$MIN_OS" "$(xcrun --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/PlugMirror.tmp" "$APP/Contents/MacOS/PlugMirror"
mv "$APP/Contents/MacOS/PlugMirror.tmp" "$APP/Contents/MacOS/PlugMirror"
cp "$ROOT/Support/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/scrcpy-server" "$APP/Contents/Resources/scrcpy-server"
cp "$ROOT/Resources/scrcpy-server-LICENSE.txt" "$APP/Contents/Resources/scrcpy-server-LICENSE.txt"
cp "$ROOT/Support/Credits.html" "$APP/Contents/Resources/Credits.html"   # shown in the About panel
if [ -f "$ROOT/Support/AppIcon.icns" ]; then
  cp "$ROOT/Support/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
# en.lproj, ja.lproj, zh-Hans.lproj, zh-Hant.lproj: the UI text, and what lets macOS show
# its own panels in the app's language and list the app under Language & Region > Apps.
xcrun xcstringstool compile "$ROOT/Support/Localizable.xcstrings" --output-directory "$APP/Contents/Resources"
codesign --force --sign - --timestamp=none "$APP"
echo "$APP"

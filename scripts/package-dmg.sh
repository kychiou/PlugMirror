#!/bin/bash
# Packages build/PlugMirror.app (from build.sh) into build/PlugMirror-<version>.dmg, with a
# read-me and an Applications shortcut, and prints the DMG's path.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/PlugMirror.app"
[ -d "$APP" ] || { echo "No $APP: run scripts/build.sh first" >&2; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$ROOT/build/PlugMirror-$VERSION.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/PlugMirror.app"
sed "s/@VERSION@/$VERSION/" "$ROOT/Support/DMG-ReadMe.txt" > "$STAGE/Read Me.txt"
ln -s /Applications "$STAGE/Applications"
# hdiutil sometimes fails with "Resource busy" right after the files are written; retry.
for attempt in 1 2 3; do
  if hdiutil create -volname PlugMirror -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null; then break; fi
  [ "$attempt" -lt 3 ] || exit 1
  sleep 5
done
hdiutil verify "$DMG" >/dev/null
echo "$DMG"

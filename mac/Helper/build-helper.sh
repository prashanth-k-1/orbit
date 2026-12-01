#!/bin/bash
# Builds "Orbit Window Helper.app" ONLY when its source changed (or it's missing). It must keep the same
# build as long as possible: macOS ties its Accessibility permission to the exact build.
set -euo pipefail
cd "$(dirname "$0")"
DEST="$HOME/Library/Application Support/Orbit/Orbit Window Helper.app"
HASH="$(cat NotchHelper.swift Info.plist | shasum -a 256 | cut -d' ' -f1)"
if [ -d "$DEST" ] && [ "$(cat "$DEST/Contents/Resources/source.hash" 2>/dev/null)" = "$HASH" ]; then
  echo "Window helper unchanged (keeps its Accessibility permission)"
  exit 0
fi
echo "Building the window helper (you'll need to allow it once in Accessibility)..."
pkill -x OrbitWindowHelper 2>/dev/null || true
TMP="$(mktemp -d)"; APP="$TMP/Orbit Window Helper.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" NotchHelper.swift -o "$APP/Contents/MacOS/OrbitWindowHelper"
cp Info.plist "$APP/Contents/Info.plist"
echo "$HASH" > "$APP/Contents/Resources/source.hash"
codesign --force --deep --sign "Orbit Local Signing" "$APP" 2>/dev/null || codesign --force --deep --sign - "$APP"
mkdir -p "$(dirname "$DEST")"; rm -rf "$DEST"; mv "$APP" "$DEST"; rm -rf "$TMP"
echo "Installed $DEST"

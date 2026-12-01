#!/bin/bash
# Makes the public download package (Dec 1): share/Orbit-<version>/ and share/Orbit-<version>.zip
#   - Orbit-Mac.zip     universal Mac app (Apple chip + Intel), Window Helper inside
#   - Orbit-Android-<v>.apk   signed with android/keystore/orbit-debug.keystore (keep that key!)
#   - How to set up Orbit.txt
# Doesn't touch the Orbit installed on this Mac or its Window Helper.
#   ./release.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

VER="$(sed -n 's/.*versionName = "\(.*\)".*/\1/p' android/app/build.gradle.kts | head -1)"
OUT="$ROOT/share/Orbit-$VER"
WORK="$(mktemp -d)"
APP="$WORK/Orbit.app"
IDENTITY="Orbit Local Signing"
echo "==> Orbit $VER"

# ---- Mac app: build for both chips and join them ----
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for A in arm64 x86_64; do
  echo "    compiling Mac app for $A..."
  swiftc -O -swift-version 5 -parse-as-library -target "$A-apple-macos13.0" mac/Sources/*.swift \
    -framework CoreBluetooth -framework CoreWLAN -framework CoreLocation -framework MapKit -framework MediaPlayer \
    -framework EventKit -framework CoreAudio -o "$WORK/Orbit-$A"
done
lipo -create "$WORK/Orbit-arm64" "$WORK/Orbit-x86_64" -o "$APP/Contents/MacOS/Orbit"
cp mac/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VER" "$APP/Contents/Info.plist"
if [ -f mac/icon.png ]; then
  ICONSET="$WORK/AppIcon.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s mac/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) mac/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# ---- Window Helper (its own universal build, inside the app) ----
H="$APP/Contents/Resources/Orbit Window Helper.app"
mkdir -p "$H/Contents/MacOS" "$H/Contents/Resources"
for A in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$A-apple-macos13.0" mac/Helper/NotchHelper.swift -o "$WORK/helper-$A"
done
lipo -create "$WORK/helper-arm64" "$WORK/helper-x86_64" -o "$H/Contents/MacOS/OrbitWindowHelper"
cp mac/Helper/Info.plist "$H/Contents/Info.plist"
cat mac/Helper/NotchHelper.swift mac/Helper/Info.plist | shasum -a 256 | cut -d' ' -f1 > "$H/Contents/Resources/source.hash"
xattr -cr "$APP"
codesign --force --sign "$IDENTITY" "$H" 2>/dev/null || codesign --force --sign - "$H"
codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null || codesign --force --sign - "$APP"

# ---- Android app ----
echo "    building Android app..."
CFG="android/.gradle/config.properties"
JBR="$(sed -n 's/^java.home=//p' "$CFG" 2>/dev/null | head -1)"
[ -d "$JBR" ] || JBR="/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home"
(cd android && JAVA_HOME="$JBR" ./gradlew -q assembleDebug)

# ---- Package ----
rm -rf "$OUT" "$OUT.zip"; mkdir -p "$OUT"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Orbit-Mac.zip"
cp android/app/build/outputs/apk/debug/app-debug.apk "$OUT/Orbit-Android-$VER.apk"
cp "docs/How to set up Orbit.txt" "$OUT/"
ditto -c -k --keepParent "$OUT" "$OUT.zip"
lipo -archs "$APP/Contents/MacOS/Orbit"; rm -rf "$WORK"
echo "Done: $OUT.zip"

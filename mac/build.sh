#!/bin/bash
# Builds Orbit.app with the Xcode command line tools (no Xcode project needed).
#   ./build.sh            build into ./build/Orbit.app
#   ./build.sh install    build and copy to /Applications, then launch it
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Orbit.app"
ARCH="$(uname -m)"   # arm64 on Apple silicon, x86_64 on Intel

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling for ${ARCH}..."
swiftc -O -swift-version 5 -parse-as-library \
  -target "$ARCH-apple-macos13.0" \
  Sources/*.swift \
  -framework CoreBluetooth -framework CoreWLAN -framework CoreLocation -framework MapKit -framework MediaPlayer -framework EventKit -framework CoreAudio \
  -o "$APP/Contents/MacOS/Orbit"

cp Info.plist "$APP/Contents/Info.plist"

# App icon (optional): generated from icon.png if present.
if [ -f icon.png ]; then
  ICONSET="build/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# The window helper (keeps windows below the notch, types codes): only rebuilt when its own source
# changed. A copy goes inside Orbit.app so a fresh Mac (a friend's) gets it on first launch.
bash Helper/build-helper.sh || echo "Window helper build failed (Orbit still works)"
HELPER="$HOME/Library/Application Support/Orbit/Orbit Window Helper.app"
[ -d "$HELPER" ] && ditto "$HELPER" "$APP/Contents/Resources/Orbit Window Helper.app"

# Sign with Orbit's own permanent local certificate (created once, kept in your login
# keychain). A stable signature lets macOS remember Orbit's permissions (Accessibility,
# Bluetooth, Location, Local Network) across updates. Falls back to ad-hoc signing.
IDENTITY="Orbit Local Signing"
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  echo "Creating Orbit's signing certificate (one time)..."
  TMP="$(mktemp -d)"
  cat > "$TMP/cfg" <<CFG
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
CFG
  if openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" \
       -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1; then
    # -legacy is needed by OpenSSL 3 for macOS to read the file; LibreSSL doesn't know it.
    openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$IDENTITY" \
      -out "$TMP/id.p12" -passout pass:orbit >/dev/null 2>&1 || \
    openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$IDENTITY" \
      -out "$TMP/id.p12" -passout pass:orbit >/dev/null 2>&1
    security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P orbit \
      -T /usr/bin/codesign >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP"
fi
if codesign --force --deep --sign "$IDENTITY" "$APP" 2>/dev/null; then
  echo "Signed with $IDENTITY"
else
  codesign --force --deep --sign - "$APP"
  echo "Signed ad-hoc (macOS may ask for permissions again after updates)"
fi
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  pkill -a -x Orbit 2>/dev/null || true   # -a: also when run by Orbit itself (auto-update)
  sleep 1
  rm -rf /Applications/Orbit.app
  cp -R "$APP" /Applications/
  /System/Library/CoreServices/pbs -update 2>/dev/null || true   # register "Send to Phone" in Finder
  open /Applications/Orbit.app
  echo "Installed to /Applications and launched. Look for the phone icon in your menu bar."
fi

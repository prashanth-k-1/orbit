#!/bin/bash
# One command to update Orbit everywhere.
#   ./update.sh          rebuild the Mac app AND send the new phone app to your phone
#   ./update.sh phone    phone app only
#   ./update.sh mac      Mac app only
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
WHAT="${1:-all}"

if [ "$WHAT" = "all" ] || [ "$WHAT" = "mac" ]; then
  echo "==> Building the Mac app"
  /bin/bash "$ROOT/mac/build.sh" install
fi

if [ "$WHAT" = "all" ] || [ "$WHAT" = "phone" ]; then
  echo "==> Building the phone app (about a minute)"
  # Use the same Java 17/21 that Android Studio uses for Gradle (newer Java breaks Gradle 8).
  JBR=""
  CFG="$ROOT/android/.gradle/config.properties"
  if [ -f "$CFG" ]; then
    JBR="$(sed -n 's/^java.home=//p' "$CFG" | head -1)"
    [ -d "$JBR" ] || JBR=""
  fi
  if [ -z "$JBR" ]; then
    for d in "$HOME"/Library/Java/JavaVirtualMachines/*{21,17}*/Contents/Home \
             /Library/Java/JavaVirtualMachines/*{21,17}*/Contents/Home; do
      if [ -x "$d/bin/java" ]; then JBR="$d"; break; fi
    done
  fi
  if [ -z "$JBR" ]; then
    echo "Couldn't find Java 17 or 21. Open the project in Android Studio and sync once, then try again."; exit 1
  fi
  export JAVA_HOME="$JBR"
  echo "    using Java at $JAVA_HOME"
  (cd "$ROOT/android" && ./gradlew --console=plain assembleDebug 2>&1 | grep -v "^> Task" ; exit ${PIPESTATUS[0]})
  APK="$ROOT/android/app/build/outputs/apk/debug/app-debug.apk"

  ADB="$HOME/Library/Android/sdk/platform-tools/adb"
  # No cable? Reach the phone wirelessly over its hotspot (works while full control ⚡ is on).
  PHONE_IP="$(defaults read app.orbit.mac lastPhoneIP 2>/dev/null || true)"
  if [ -x "$ADB" ] && [ -n "$PHONE_IP" ]; then
    "$ADB" connect "$PHONE_IP:5555" >/dev/null 2>&1 || true
    sleep 1
  fi
  ORBIT_SEND() {
    pgrep -x Orbit >/dev/null || open /Applications/Orbit.app
    sleep 3
    KEY="$(cat "$HOME/Library/Application Support/Orbit/url.key" 2>/dev/null || true)"
    open "orbitmac://install-phone-app?k=$KEY&path=$(printf '%s' "$APK" | sed 's/ /%20/g')"
  }
  SERIAL=""
  if [ -x "$ADB" ]; then
    # Orbit keeps a wireless adb connection too, so pick one device: USB first.
    SERIAL="$("$ADB" devices | sed -n '2,$p' | grep -w device | awk '{print $1}' | grep -v ':' | head -1 || true)"
    [ -z "$SERIAL" ] && SERIAL="$("$ADB" devices | sed -n '2,$p' | grep -w device | awk '{print $1}' | head -1 || true)"
  fi
  INSTALLER=""
  [ -n "$SERIAL" ] && INSTALLER="$("$ADB" -s "$SERIAL" shell dumpsys package app.orbit | grep -m1 -o 'installerPackageName=[^ ]*' | cut -d= -f2 | tr -d '\r' || true)"

  if [ -z "$SERIAL" ] || [ "$INSTALLER" = "app.orbit" ]; then
    # Orbit installed itself last time → Android lets it update itself silently (no tap, no cable).
    echo "==> Sending it to your phone over Orbit (installs by itself)"
    ORBIT_SEND
    echo "Done. Your phone installs the update by itself in a few seconds."
  else
    # Installed by the computer last time: install once over adb and mark Orbit as its own
    # installer, so every update after this one goes silently over Orbit.
    echo "==> Installing on your phone ($SERIAL) — if the phone asks, tap Install (only this once)"
    if "$ADB" -s "$SERIAL" install -r -t -i app.orbit "$APK"; then
      "$ADB" -s "$SERIAL" shell am start -n app.orbit/.MainActivity >/dev/null 2>&1 || true
      echo "Done. From now on updates install by themselves."
    else
      echo "    the phone refused the cable install (it was probably locked); sending it over Orbit instead"
      ORBIT_SEND
    fi
  fi
fi

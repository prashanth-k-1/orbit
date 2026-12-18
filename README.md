# Orbit — Android ↔ Mac link

An "Apple-style" link between an Android phone and a Mac. **No cloud, no account:** only your paired
phone and Mac talk to each other, over your Wi-Fi / the phone's hotspot or Bluetooth LE, end-to-end encrypted.

## What it does
- **Notch island** at the top of the Mac screen (fits around a real camera notch): phone battery, signal,
  5G/4G, internet speed. It grows for notifications, texts, one-time codes (shown big and copied), calls,
  timers. Drop files or links on it to send them to the phone.
- **Menu** (click the pill): notifications with reply, send files, clipboard history, ring / lock / find the
  phone, calls (answer, decline, dial), phone photos, received files, and the switches a normal app may change:
  **Location, Focus, Ring/Vibrate**.
- **Clipboard both ways** (phone screenshots too), **links both ways**, **phone media controls**, **Find my phone** with a map.
- **Privacy:** Touch ID before Calls and Photos, Private mode, quiet hours. The Mac can never unlock or show the phone.
- **Banking apps:** many refuse to open while an accessibility service is on. Orbit steps aside by itself
  when one opens and comes back afterwards ("Payment mode").
- No Developer options needed and no screen tapping: only what a normal app is allowed to do.

## Install
Needs macOS 13+ (Apple chip or Intel) and Android 10+, on the same Wi-Fi (or the Mac on the phone's hotspot).

1. **Download** `Orbit-<version>.zip` from [**Releases**](https://github.com/prashanth-k-1/orbit/releases/latest) and unzip it.
   Inside: `Orbit-Mac.zip`, `Orbit-Android-<version>.apk` and `How to set up Orbit.txt`.
2. **Mac:** unzip `Orbit-Mac.zip`, drag **Orbit.app** into Applications and open it.
   macOS blocks apps from outside the App Store the first time: System Settings › Privacy & Security ›
   **Open Anyway**. Allow Bluetooth, Local Network and Notifications. A black pill appears at the top of the screen.
3. **Phone:** copy the `.apk` to the phone and open it (allow "Install unknown apps"; if Play Protect warns,
   More details › Install anyway). Then Settings › Apps › Orbit › ⋮ › **Allow restricted settings**.
4. **Pair:** Mac — click the pill › **Pair a phone**. Phone — Orbit › **Pair with your Mac** › scan the QR code.
5. **Finish setup:** in the phone app, tap each row under "Finish setup" and allow it. On Xiaomi, Samsung,
   Vivo, Oppo or Realme also set Orbit's battery use to **Unrestricted**.
6. *Optional:* System Settings › Privacy & Security › Accessibility › **Orbit Window Helper**
   (auto-fills one-time codes on the Mac).

Banking apps, updates and the one-time computer step for automatic Payment mode are explained in
[docs/How to set up Orbit.txt](docs/How%20to%20set%20up%20Orbit.txt).

## Build
| Path | What |
|---|---|
| `mac/` | SwiftUI Mac app, built with `swiftc` by `mac/build.sh` (Xcode command line tools, no Xcode project). `mac/Helper/` = Orbit Window Helper (moves windows below the notch, types codes; needs Accessibility). |
| `android/` | Kotlin/Compose phone app `app.orbit` (Gradle 8.14, needs Java 17–21). |
| `release.sh` | Builds the download package into `share/`. |
| `update.sh` | Builds and installs both apps on your own devices. |
| `PROTOCOL.md` | Wire format (partly outdated; the code is the reference). |

```bash
./release.sh
```

## Security
- QR pairing carries a one-time 256-bit secret that never travels over the network; only local-network addresses are accepted.
- Each connection derives fresh keys (HKDF-SHA256) and encrypts everything with AES-256-GCM.
- `orbitmac://` actions that change something need a per-Mac secret key or your confirmation.

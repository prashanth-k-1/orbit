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
- **Clipboard both ways**, **links both ways**, **phone media controls**, **phone as a trackpad/keyboard for the Mac**.
- **Privacy:** Touch ID before Calls and Photos, Private mode, quiet hours. The Mac can never unlock or show the phone.
- **Banking apps:** many refuse to open while an accessibility service is on. Orbit steps aside by itself
  when one opens and comes back afterwards ("Payment mode").
- No Developer options needed and no screen tapping: only what a normal app is allowed to do.

## Install
Download the latest package (Mac app + phone app + setup guide) from **Releases**, or build it yourself.
The setup steps are in [docs/How to set up Orbit.txt](docs/How%20to%20set%20up%20Orbit.txt).

Needs macOS 13+ (Apple chip or Intel) and Android 10+.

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

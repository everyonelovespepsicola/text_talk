# TextTalk E2EE

[![Try Me](https://img.shields.io/badge/Try_Me-Launch_Web_App-00E676?style=for-the-badge&logo=googlechrome&logoColor=white)](https://everyonelovespepsicola.github.io/text_talk/)
[![Latest Release](https://img.shields.io/github/v/release/everyonelovespepsicola/text_talk?style=for-the-badge&label=Download_Release&color=2979FF)](https://github.com/everyonelovespepsicola/text_talk/releases/latest)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg?style=for-the-badge)](LICENSE)

**Live Web App (Try Me):** https://everyonelovespepsicola.github.io/text_talk/

> **Note on Web vs. Native:** The GitHub Pages web app runs **Torrent Swarm (WebRTC)** and **Cloud Relay (`ntfy`)** modes directly in your browser. **Dark Web (`.onion`)** mode requires the **Windows** or **Android** app because browsers cannot execute Tor or open raw SOCKS5/TCP sockets.

---

## Overview

**TextTalk E2EE** is a cross-platform, end-to-end encrypted chat and peer-to-peer file-sharing application built with Flutter (`flutter_tak/`). Every room is isolated by a **Room Name + Secret PIN** (`roomName:pin`), and every message and attachment is encrypted client-side before leaving your device.

---

## Everything TextTalk Offers

### 1. End-to-End Encryption (Client-Side)
- **AES-256-GCM** authenticated encryption with a fresh random 12-byte nonce per message (`v2:` payload format) and per binary attachment (`TTB1` zero-Base64-bloat binary format).
- **PBKDF2-HMAC-SHA256** (10,000 iterations, 256-bit derived key) using your canonical `roomName:pin` secret, paired with SHA-256 topic hashing so different room names or PINs never collide.

### 2. Three Per-Room Network & Transport Modes
Each chat room independently chooses how peers connect:
- **Torrent Swarm *(Default)*:** Discovers room peers over WebTorrent WebSocket trackers (`wss://tracker.openwebtorrent.com`, `wss://tracker.webtorrent.dev`, plus customizable trackers in Settings) and establishes direct peer-to-peer **WebRTC DataChannels** (using STUN NAT traversal via Google & Cloudflare STUN servers). Works across Windows, Android, and Web.
- **Dark Web (`.onion`) *(Windows & Android)*:** Bundles an embedded standalone C-Tor daemon (`tor.exe` on Windows, `libTor.so` on Android) compiled from official upstream Tor source **without `--enable-gpl`** (`--disable-module-pow`, 3-clause BSD). Automatically provisions persistent v3 Ed25519 `.onion` hidden services (`ADD_ONION`) per room with isolated Tor `DataDirectory` subfolders, dials peers over pure-Dart SOCKS5 (`ATYP=0x03`, preventing local DNS leaks), and optionally routes relay HTTP requests through Tor's `HTTPTunnelPort`.
- **Cloud Relay (`ntfy`):** Zero-configuration encrypted fallback over `https://ntfy.sh` or any self-hosted `ntfy` server URL, with a live relay ping button and configurable history-on-join window (`all`, `12h`, `5m`, `5s`).

### 3. Direct LAN / Socket Peer-to-Peer Engine
- Direct local TCP socket connections (`P2pSocketEngine`) for local Wi-Fi / LAN peers and direct `.onion` socket streams with ephemeral port fallbacks so multiple active rooms never clash on ports.

### 4. Encrypted Multi-File & Folder Torrents (`Torrents` Tab)
- Send individual files or entire directory trees directly in chat or manage transfers from the dedicated **Torrents** tab (`RoomTorrentManager`).
- Files are split into **SHA-256-verified pieces**, encrypted end-to-end, and seeded/downloaded across peers with progress tracking, pause/resume, and multi-file integrity verification.

### 5. Multi-Room Sessions, Invites & QR Codes
- **Persistent Active Rooms:** Switching back to the Home screen keeps visited rooms connected in the background (`IndexedStack`), showing a green **Active** dot, live message previews, timestamps, and unread message counts.
- **Room Management:** Create or join via passkey / invite code, **Share Invite Code & QR** (with camera QR scanning on mobile), **Edit Chat** (rename room / switch transport mode), **Leave Room**, or **Delete Chat**.

### 6. Themes & Bundled Emoji Suite
- **Five Dark City Themes** (`Tokyo Midnight`, `New York Cyber`, `London Fog`, `Paris Twilight`, `Berlin Pulse`) plus an automatic **Onion Dark** stealth theme whenever you enter a `.onion` room.
- **Full Categorized Emoji Suite** backed by bundled `NotoColorEmoji` (and `Segoe UI Emoji` on Windows).

### 7. Cross-Platform Targets & Built-In Self-Test Harness
- **Windows (`x64`):** Standalone desktop executable (`text_talk_flutter.exe`) + bundled non-GPL `tor.exe`.
- **Android:** Universal and ABI-split APKs (`arm64-v8a`, `armeabi-v7a`) + bundled non-GPL `libTor.so`.
- **Web:** Static Flutter Web app deployed to GitHub Pages.
- **Internal Test Harness (`TEXTTALK_TEST_MODE=true`):** Headless `--auto-test` runner, in-app `[TEST]` dock tab, and offline `InMemoryRelayBus` loopback suite (`test-only.ps1`).

---

## Downloads

Prebuilt Windows and Android binaries are available on the [Releases page](https://github.com/everyonelovespepsicola/text_talk/releases/latest):
- **Windows (`x64`):** Download `TextTalk-v1.2.0-windows-x64.zip`, extract, and run `text_talk_flutter.exe` (includes bundled `tor.exe`, `LICENSE`, and `THIRD-PARTY-LICENSES.txt`).
- **Android:** Download and install `texttalk-1.2.0-flutter-release.apk` (Universal APK supporting `arm64-v8a` & `armeabi-v7a` with bundled `libTor.so`).

---

## Building & Testing From Source

### Compile Non-GPL Tor (`tor.exe` & `libTor.so`)
Requires MSYS2 (for Windows `tor.exe`) and Android NDK (for Android `libTor.so`):
```powershell
.\flutter_tak\fetch_tor.ps1 -Target all
```

### Build Release Packages (APK, Windows, Web)
```powershell
.\flutter_tak\publish.ps1
```

### Run Static Analysis, Unit/Widget Tests & App Self-Test Harness
```powershell
.\test-only.ps1
```

---

## Licensing

- **TextTalk E2EE** source code is licensed under the **GNU General Public License v3.0 (GPLv3)** — see [LICENSE](LICENSE).
- **Third-Party Components:** Compiled Tor (`0.4.9.18`, 3-clause BSD without `--enable-gpl`), OpenSSL (`3.5.0`, Apache 2.0), Libevent (`2.1.12-stable`, 3-clause BSD / OpenBSD / MIT), zlib (`1.3.1`), Zstandard (`1.5.7`, 3-clause BSD), XZ Utils (`5.8.4`, 0BSD), and Noto Color Emoji (`SIL OFL 1.1`) notices are documented in [THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt).

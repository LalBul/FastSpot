<p align="center">
  <img src="assets/icon.png" width="88" height="88" alt="FastSpot Icon">
</p>

<h1 align="center">FastSpot</h1>

<p align="center">
  <strong>Native macOS menu-bar per-app audio router, 10-band equalizer, and direct AirPlay 2 streamer.</strong><br>
  Route Spotify to your HomePod while keeping YouTube, games, and notifications on your Mac — with zero virtual audio drivers.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.2%2B-black?style=flat-square&logo=apple" alt="macOS 14.2+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-0A84FF?style=flat-square" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-Pure%20Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="Pure Swift">
  <img src="https://img.shields.io/badge/Dependencies-Zero-1FD673?style=flat-square" alt="Zero Dependencies">
  <img src="https://img.shields.io/badge/License-MIT-gray?style=flat-square" alt="MIT License">
</p>

---

## Why FastSpot?

Spotify on macOS does not support AirPlay, and switching macOS's system output to a HomePod sends *every* sound — browser videos, calls, games, and system alerts — to your speaker.

**FastSpot** solves this cleanly in pure native Swift:
- **No kernel extensions or virtual audio drivers** — uses macOS 14.2+ CoreAudio Process Taps (`AudioHardwareCreateProcessTap`).
- **Simultaneous multi-output mixing** — send Spotify to your HomePod over AirPlay 2 while independently controlling Chrome/YouTube volume on MacBook speakers or AirPods.
- **Engineered for ultra-low CPU** — 0.0% idle CPU, event-driven CoreAudio listeners, NEON-vectorized DSP, zero-allocation packet encryption, and Apple Silicon E-core scheduling so Performance cores stay free for games and heavy apps.

## Features

- **Per-App Output Routing & Volume** — Assign any running app (Spotify, Chrome, Safari, Arc, Discord, etc.) to an AirPlay 2 speaker, Mac speakers, headphones, or system bypass, with independent `0–150%` volume and mute controls.
- **10-Band Real-Time Graphic Equalizer** — `32 Hz – 16 kHz` interactive curve with 64-bit `SIMD2<Double>` biquad filtering, soft-clipping limiter, 7 presets (*Flat, Bass Boost, Vocal / YouTube, Warm, Electronic, Acoustic, Late Night*), and selectable output scope (*HomePod / Mac / All Outputs*).
- **Direct AirPlay 2 Engine** — Built-in Bonjour (`_airplay._tcp`) discovery, HAP transient pairing, NTP clock sync, RTCP retransmit buffer, independent HomePod volume slider, configurable buffer latency (`0.5 s / 0.8 s / 1.2 s`), and live stereo VU meter.
- **Zero-Allocation Hot Path** — Custom NEON SIMD RFC 8439 ChaCha20-Poly1305 packet sealer, connected UDP socket with micro-burst pacing, raw-pointer resampling ring buffer, and automatic silence fast-path.
- **Native Menu-Bar Experience** — Auto-dismisses on outside click, `⌘Tab`, Space switch, or `Esc`; optional launch at login via `SMAppService`.

## Installation

### Option 1: Download Prebuilt DMG
1. Download **`FastSpot-2.2.0-arm64.dmg`** from the [Releases](https://github.com/LalBul/FastSpot/releases/latest) page.
2. Open the DMG and drag **FastSpot.app** into **Applications**.
3. Because FastSpot is ad-hoc signed (not notarized with a paid Apple Developer ID), clear the quarantine attribute before first launch:
   ```bash
   xattr -cr /Applications/FastSpot.app
   ```
4. Launch **FastSpot** from Applications — its lightning-wave icon will appear in your menu bar.

### Option 2: Build from Source (Recommended)
Only Xcode Command Line Tools (`xcode-select --install`) are required — **no Swift packages, no Homebrew dependencies, no Electron**.

```bash
git clone https://github.com/LalBul/FastSpot.git
cd FastSpot
./build.sh
open /Applications/FastSpot.app
```

Additional build flags:
- `./build.sh --no-install` — build & ad-hoc sign `build/FastSpot.app` without installing into `/Applications`.
- `./build.sh --dmg` — also package a distributable disk image at `build/FastSpot-2.2.0-arm64.dmg`.

## Permissions & HomePod Setup

1. **System Audio Recording** — Required once by macOS for CoreAudio Process Taps so FastSpot can capture audio from individual apps while muting them on Mac speakers. FastSpot never records or uploads audio; all processing happens locally in memory.
2. **Local Network** — Required to discover AirPlay 2 speakers via Bonjour and stream audio on your LAN.
3. **HomePod Access Setting** — For direct transient AirPlay 2 pairing, make sure the Apple **Home** app is set to:
   **Home Settings → Speakers & TV → Allow Access → Everyone on the Same Network**.

## Architecture

```
Selected App(s) ──► CoreAudio Process Tap (C IOProc, .mutedWhenTapped)
                         │
                         ▼
             StereoResamplingRingBuffer (Raw Pointers, Hermite, NEON Silence Detect)
                         │
            ┌────────────┴────────────┐
            ▼                         ▼
   AirPlay 2 Bus (44.1 kHz)    Local AUHAL Bus (48 kHz, ~18 ms lip-sync)
            │                         │
   Equalizer10Band (SIMD2<Double>)  Equalizer10Band (optional scope)
            │                         │
   FastChaChaPolySealer (NEON)    Mac Speakers / AirPods / Headphones
            │
   UDP Micro-Burst (E-Core QoS) ──► HomePod / AirPlay 2 Speaker
```

### Source Layout
| File | Responsibility |
|---|---|
| `Sources/FastSpotApp.swift` | Menu-bar `NSStatusItem`, popover lifecycle, reliable auto-dismiss monitors |
| `Sources/MenuBarPopoverView.swift` | SwiftUI popover UI, per-app mixer rows, interactive 10-band EQ curve, VU meter |
| `Sources/AudioRouterEngine.swift` | Event-driven CoreAudio/Workspace monitoring, multi-bus mixing & state management |
| `Sources/ProcessAudioCapture.swift` | CoreAudio Process Taps (`AudioDeviceCreateIOProcID`), local AUHAL output, icon cache |
| `Sources/EqualizerDSP.swift` | `UnfairLock`, NEON `SIMD2<Double>` 10-band biquad EQ, raw-pointer resampling ring buffer |
| `Sources/AirPlay2Client.swift` | Bonjour discovery, HAP SRP-6a pairing, zero-alloc ChaCha20-Poly1305, RTP/NTP/RTCP engine |
| `Sources/FastSpotIcon.swift` | Vector WaveBolt menu-bar and badge icon renderer |

## Requirements

- **macOS 14.2 (Sonoma) or later** (required for `AudioHardwareCreateProcessTap`)
- **Apple Silicon** (`arm64`)
- **AirPlay 2 speaker** (HomePod, HomePod mini, Apple TV, etc.) for wireless streaming — local per-app mixer & EQ work on any Mac speakers/headphones without AirPlay.

## License

[MIT](LICENSE)

<div align="center">

<img src="docs/assets/app-icon.png" width="128" height="128" alt="LumixFast App Icon" />

# LumixFast

**A Native, Ultra-Fast iOS Photo Transfer & RAW+JPG Library Engine for Panasonic Lumix Cameras**

*Fast. Native. Liquid Glass.*

<p>
  <a href="https://github.com/LingHunHuaShi/lumix-fast/actions/workflows/build-ios.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/LingHunHuaShi/lumix-fast/build-ios.yml?style=for-the-badge&logo=apple&label=iOS%20CI%20Build&color=0A84FF" alt="iOS CI Build" />
  </a>
  <img src="https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6.0" />
  <img src="https://img.shields.io/badge/iOS-17.0%2B%20%7C%20iOS%2026%20Liquid%20Glass-1C1C1E?style=for-the-badge&logo=apple&logoColor=white" alt="iOS 17+ / iOS 26 Liquid Glass" />
  <img src="https://img.shields.io/badge/Dependencies-Zero-30D158?style=for-the-badge" alt="Zero Dependencies" />
</p>

<p>
  <a href="README.md">简体中文</a> &nbsp;·&nbsp; <strong>English</strong>
</p>

<p>
  <a href="#-promo-film">Promo Film</a> &nbsp;·&nbsp;
  <a href="#-highlights">Highlights</a> &nbsp;·&nbsp;
  <a href="#-comparison">Comparison</a> &nbsp;·&nbsp;
  <a href="#-architecture--performance">Architecture</a> &nbsp;·&nbsp;
  <a href="#-camera-setup">Camera Setup</a> &nbsp;·&nbsp;
  <a href="#-build--install">Build &amp; Install</a>
</p>

<br />

<img src="docs/assets/hero-showcase.png" width="100%" alt="LumixFast — BLE-to-Wi-Fi Auto-Wake, 260 MB/s USB-C Streaming Transfer, and Native iOS 26 Library" />

</div>

---

## ✨ Why LumixFast?

Every `RAW + JPG` shot on modern full-frame Panasonic Lumix bodies (such as DC-S5M2, S9, G9II, GH7, and S1II) weighs **40–55 MB**. In real-world shoots, standard transfer workflows often get in the way:

- **Wireless setup is clunky and stalls easily**: Diving into camera Wi-Fi menus every time slows you down, and legacy `:50001` HTTP endpoints easily wedge under pipelining or concurrent thumbnail traffic.
- **USB-C 10Gbps bandwidth goes untapped**: USB-C iPhones paired with Lumix `PC(Storage)` or UHS-II card readers can push **150–260 MB/s**, yet lack a dedicated Lumix-aware client with `RAW+JPG` pairing, dedup, and real-time throughput telemetry.
- **Cluttered RAW & video workflows**: Originals get split apart in Photos, lose filenames, lack clear `RAW` / `RAW+J` / video badges, or suffer from sideways portrait thumbnails and sluggish grids.

**LumixFast** is built from scratch in **pure native Swift 6 + UIKit** with **zero third-party dependencies**, engineered around Panasonic's **LUMIX Lab BLE-to-Wi-Fi protocol**, legacy Wi-Fi direct APIs, and Apple's low-level USB/PhotoKit pipelines.

---

## 🎬 Promo Film

<div align="center">

<img src="docs/assets/promo-preview.gif" width="92%" alt="LumixFast 60-Second Promo Film Highlights" />

<br />

> 📺 **Watch the full 60-second 1080p 60fps promo film (with AI voiceover, 120 BPM soundtrack & SFX)**: [`docs/assets/lumixfast-promo.mp4`](docs/assets/lumixfast-promo.mp4)

<details>
<summary>🖼️ Expand full HD video poster & direct link</summary>
<br />
<a href="docs/assets/lumixfast-promo.mp4">
  <img src="docs/assets/video-poster.png" width="88%" alt="Watch LumixFast 60s 1080p60 Promo Film" />
</a>
</details>

</div>

---

## 🚀 Highlights

### 1. Four-Engine Unified Transport (BLE-to-Wi-Fi Auto-Wake + Legacy Wi-Fi + Dual USB-C)
All transports implement the unified [`CameraPhotoSource`](Sources/LumixFast/Models/CameraModels.swift) protocol, sharing the exact same date-grouped gallery, `RAW+JPG` pairing, and cross-link deduplication database:

| Link Mode | Underlying Engine | Typical Speed | Best For |
| :--- | :--- | :--- | :--- |
| **Wi-Fi BLE Auto (LUMIX Lab · Recommended)** | `CoreBluetooth` (`1FE71B85`) + HTTPS `:443` REST + TLS certificate pinning | 5GHz Wireless | Modern bodies (**S5M2 / S5M2X / S9 / G9II / GH7 / S1II**): **auto-reconnects over BLE on power-on, remotely wakes the 5GHz/2.4GHz hotspot without touching camera menus**, switches **SD1 / SD2**, sends `wifioff` on disconnect, and works on both paid certs and **free sideload / LiveContainer** |
| **Wi-Fi Manual Direct (Legacy)** | SSDP discovery + XOR handshake (`/cam.cgi` & UPnP CDS) + isolated `:50001` | 5GHz Wireless | Broad compatibility with older Lumix bodies (S5 / GH6, etc.), custom camera IP, and anti-wedge preview isolation |
| **USB-C Auto Discovery** | Apple `ImageCaptureCore` + iOS 17+ direct MSC fast-path | ~60 – 130 MB/s | Automatic discovery when plugging in a `PC(Storage)` camera or USB-C card reader |
| **USB-C Storage Volume** | `UIDocumentPicker` security-scoped direct `DCIM/` read | **~150 – 260 MB/s** | **Heavy RAW shoots**: full UHS-II reader throughput, zero camera battery drain, unrestricted dual-slot switching |

### 2. Apple Photos-Grade Native iOS 26 UI
- **Clean 3-Tab Architecture (`Transfer` / `Albums` / `Settings`)**:
  - **Transfer**: Minimal Wi-Fi / USB-C entry hub with streamlined connection flows (verbose camera menu, USB, and VPN troubleshooting live cleanly inside a native `?` `.medium()` sheet).
  - **Albums**: Aggregates `LumixFast`, `LUMIX Lab`, and System Photos with automatic `RAW` / `RAW+J` / Video detection.
  - **Settings**: Uniform 29×29 Apple Settings rounded icon tiles for Wi-Fi mode, paired Bluetooth camera, target album, thumbnail cache cap, and a dedicated full-screen **Debug Log** screen (no permanent bottom drawer).
- **Edge-to-Edge Sharp Grid, Date Grouping & Pinch-to-Zoom**:
  - Full-bleed sharp-corner (`1.5pt` spacing) photo grid across both **Transfer** and **Albums**, grouped by shooting date (`Today` / `Yesterday` / `M/d`) with one-tap **Select Day / Deselect Day** in selection mode.
  - **Pinch-to-zoom across `1 / 2 / 4 (default) / 8` columns** with pinch-centroid anchoring, haptic ticks, post-step cooldown, and automatic corner-badge hiding at 8-column contact-sheet density — plus **Square Grid / Aspect Ratio Grid** switching.
- **Native Pull-Down Menus & Unified Filtering**:
  - Zero stacked top segmented bars; unified **`All / RAW / JPEG / Video`** filter in both tabs, plus an independent combinable **`Unimported Only`** toggle in Transfer.
- **Restrained Genuine iOS 26 Liquid Glass**:
  - Strictly follows iOS 26 HIG: real `UIGlassEffect` & `.glass()` / `.prominentGlass()` only on navigation bars, the slim `56pt` single-row transfer capsule, and the `54pt` minimal full-screen preview bar — zero live glass on content cards or scrolling cells for locked **120Hz ProMotion**.

### 3. User-First 6-Tier Preemption & End-to-End Video Support
- **Instant Full-Screen Preview**: Opening any item registers an exclusive `.preview` demand token that pauses/cancels off-screen thumbnails and background paging so 100% of camera bandwidth serves the active photo.
- **Two-Tier Thumbnails + Two-Level Cache**: Compact `240px` grid thumbnails backed by isolated RAM caches and a configurable **Disk LRU cache (default 100 MB, customizable 0–4096 MB)** for **0–1 ms** repeat opens.
- **Direct `.RW2` Tag `0x002E` Seek & Portrait EXIF Fix**: Parses Panasonic `.RW2` (TIFF magic `0x0055`) IFD0 Tag `0x002E` (`JpgFromRaw`) and `0x0112` Orientation directly without slow RawCamera demosaicing.
- **Complete Video Pipeline**: Surfaces LUMIX Lab video durations, extracts video poster frames via `AVAssetImageGenerator` for USB External Storage, imports original `.MP4`/`.MOV` clips into Photos, and plays imported videos natively via **`AVPlayerViewController`** with full video sharing.

### 4. Decoupled Streaming Pipeline & Lossless RAW+JPG Pairing
- **4 MB Page-Aligned POSIX Streaming** (`FastFileStreamer`) paired with a bounded staging queue and **PhotoKit micro-batch transactions** (up to 5 items per `performChanges`, cutting `assetsd` overhead by **4–6×**).
- **Single-Asset RAW+JPG Merging**: Combines paired files cleanly into one `PHAsset` (`.photo` = JPG, `.alternatePhoto` = `.RW2`) while preserving EXIF, capture date, and original filenames (`Pxxxxxxx.JPG` / `Pxxxxxxx.RW2`).
- **SD Card Safety Guarantee**: Read-only access on external volumes — original SD card files are never modified or deleted.
- **Native `.medium()` EXIF Inspector Sheet**: Tap `ⓘ` or swipe up in full-screen preview to inspect focal length, aperture, shutter, ISO, camera/lens model, dimensions, and file size without cluttering the photo.

---

## ⚖️ Comparison

| Feature | **LumixFast** | LUMIX Lab / Sync | iOS Photos Import |
| :--- | :---: | :---: | :---: |
| **BLE Auto-Wake 5GHz Hotspot + Legacy Wi-Fi + Dual Slots** | ✅ Zero camera menu taps · Free sideload friendly | ✅ Official app | ❌ Not supported |
| **USB-C 10Gbps Camera + UHS-II Card Reader** | ✅ Dual-engine up to ~260 MB/s | ❌ Wireless-centric | ⚠️ No RAW filter / speed HUD |
| **Single-Asset RAW+JPG Merging & EXIF** | ✅ Original filenames preserved | ⚠️ Sometimes split/resized | ✅ Basic |
| **Date Headers + `1/2/4/8` Pinch Zoom + RAW/JPEG/Video Filter** | ✅ Per-day select + combinable Unimported filter | ⚠️ Limited layout/filter | ⚠️ Basic filters |
| **Instant Grid (64KB EXIF / RW2 0x002E)** | ✅ 0–1 ms cache · 120Hz | ⚠️ Slow thumbnails | ⚠️ Heavy decode |
| **Native iOS 26 Liquid Glass · AVPlayer · EXIF Sheet** | ✅ Pure Swift 6 UIKit | ❌ Non-native chrome | ⚠️ No live MB/s |
| **Free, Open Source, Zero Tracking, LiveContainer Ready** | ✅ 100% local & open | ❌ Proprietary | ✅ Built-in |

---

## 🧠 Architecture & Performance

```mermaid
flowchart LR
    subgraph Sources["Unified CameraPhotoSource"]
        L["LUMIX Lab Wi-Fi\nBLE 1FE71B85 Auto-Wake\nHTTPS :443 + TLS Pinning"]
        W["Legacy Wi-Fi Direct\nSSDP + XOR Handshake\n/cam.cgi + :50001 Lanes"]
        U1["USB Auto\nImageCaptureCore\niOS 17+ Direct MSC URL"]
        U2["USB External Volume\nUIDocumentPicker\n4MB POSIX + AVFoundation"]
    end

    subgraph Scheduler["User-First Preemption & Decoding"]
        P["PriorityDemandController\nP60 Transfer > P50 Preview\n> P40 Visible > Background"]
        C["InFlightImageCoalescer\nDedup + Dynamic Promote"]
        D["ImageThumbnailCache\n64KB EXIF / RW2 0x002E\nRAM + Disk LRU"]
    end

    subgraph Pipeline["Decoupled TransferCoordinator"]
        Q["BoundedStagingBuffer\nCapacity ×4"]
        PK["PhotoLibraryImporter\nMicro-Batch ×5\nRAW+JPG Pair / Video"]
        DB["ImportHistoryStore\nCross-Link Dedup Key"]
    end

    L & W & U1 & U2 --> P --> C --> D
    L & W & U1 & U2 --> Q --> PK --> DB
```

---

## 📷 Camera Setup

### Option A: Wi-Fi BLE Auto-Wake (Recommended for LUMIX Lab Bodies)
1. **One-time Bluetooth Pairing**: Power on your camera (close official LUMIX Lab from background) → Camera Menu **Setup (Wrench) → Bluetooth → Bluetooth Function → Pairing → Add New Device** → In LumixFast (**Transfer → Wi-Fi**), scan, select your camera, and tap **Yes** on the camera screen.
2. **Daily Transfer**: Power on the camera — LumixFast automatically reconnects over BLE → tap **Enable Camera Wi-Fi** to remotely wake the hotspot. On free sideload / LiveContainer, paste the auto-copied password once with **Auto-Join** enabled; afterwards, iOS auto-joins outdoors or switches in one tap from Control Center indoors.
3. Disable any active VPN (including LocalDevVPN) if hotspot detection stalls.

### Option B: USB-C High-Speed Wired Transfer
> [!IMPORTANT]
> **One-time setup on your Lumix camera before USB-C direct connection** (tested on DC-S5M2):
> 1. Menu: **Setup (Wrench) → `IN/OUT` → `USB`**
> 2. **`USB Power Supply`** → **`OFF`** (prevents USB-PD negotiation loops due to iPhone's 4.5W output limit)
> 3. **`USB Mode`** → **`PC(Storage)`** (do not use `PC(Tether)` or `LUMIX Flow`)
> 4. Use a **USB 3.0 / 3.2 (5Gbps / 10Gbps) data cable** (standard charging cables cap out at USB 2.0 ~35 MB/s)

- **Maximum Speed (~150–260 MB/s)**: Insert your SD card into a **USB-C UHS-II card reader** → open **Transfer → USB-C → Select SD Card / Folder** for zero camera battery drain and full card-reader throughput.
- For deep USB hardware benchmarks and protocol notes, see [`docs/usb-research.md`](docs/usb-research.md).

---

## 🛠️ Build & Install

**No paid Apple Developer Program membership or restricted entitlements required.** Free Personal Team Apple ID sideloading and **LiveContainer** support every feature (BLE-to-Wi-Fi, USB `ImageCaptureCore`, External Volumes, and PhotoKit).

### Option 1: Direct `.ipa` Download (No Unzip, No Mac Required)

1. Download the latest timestamped unsigned `.ipa` (`LumixFast-YYYYMMDD-HHMM-unsigned.ipa`, UTC+8) directly from the rolling `latest` GitHub Release (automatically rebuilt with **Xcode 26+ / iOS 26 SDK** with the bundled App Icon — **raw `.ipa`, no `.zip` extraction needed**):
   - 👉 **[Open Latest Release to Download `.ipa`](https://github.com/LingHunHuaShi/lumix-fast/releases/latest)**
2. Install onto your iPhone via **LiveContainer**, **SideStore**, **AltStore**, or **Sideloadly**.
3. You can also trigger manual builds anytime via [Actions → Build iOS Unsigned IPA](https://github.com/LingHunHuaShi/lumix-fast/actions/workflows/build-ios.yml).

### Option 2: macOS + Xcode 26
```bash
brew install xcodegen
xcodegen generate
open LumixFast.xcodeproj
```
Select your Signing Team, connect your iPhone, and run using the **Release** configuration for full transfer speed.

### Option 3: Windows 11 + WSL2 + `xtool` (Local Builds Without a Mac)
Full automation scripts live in `scripts/` — see [`docs/wsl-xtool-setup.md`](docs/wsl-xtool-setup.md) for the complete walkthrough.

---

<div align="center">

If **LumixFast** accelerates your Panasonic Lumix workflow, consider giving the repo a ⭐ **Star**!

Made with ❤️ for Panasonic Lumix Photographers · Co-crafted with **Gemini Neon**

</div>

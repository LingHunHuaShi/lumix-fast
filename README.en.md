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

<img src="docs/assets/hero-showcase.png" width="100%" alt="LumixFast — Triple-Link Camera Grid, 246 MB/s Streaming Transfer, and Imported EXIF Library" />

</div>

---

## ✨ Why LumixFast?

Every `RAW + JPG` shot on modern full-frame Panasonic Lumix bodies (such as the DC-S5M2) weighs **40–55 MB**. In real-world shoots, standard transfer workflows often get in the way:

- **Wireless transfers stall easily**: Panasonic's embedded `:50001` HTTP server wedges under HTTP/1.1 pipelining or reused Keep-Alive sockets, leaving thumbnails spinning and full-screen previews stuck behind background traffic.
- **USB-C 10Gbps bandwidth goes untapped**: USB-C iPhones paired with Lumix `PC(Storage)` or UHS-II card readers can push **150–260 MB/s**, yet lack a dedicated Lumix-aware client that handles `RAW+JPG` pairing, dedup, and real-time throughput telemetry.
- **Cluttered RAW management**: Originals get split apart in the Photos library, lose filenames, lack clear `RAW` / `RAW+JPG` badges, or show sideways portrait thumbnails.

**LumixFast** is built from scratch in **pure native Swift 6 + UIKit** with **zero third-party dependencies**, engineered specifically around Panasonic's Wi-Fi protocol and Apple's low-level USB/PhotoKit pipelines.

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

### 1. Triple-Link Unified Transport (Wi-Fi 5GHz + USB-C Auto + UHS-II Reader)
All three transports implement the unified [`CameraPhotoSource`](Sources/LumixFast/Models/CameraModels.swift) protocol, sharing the exact same gallery, `RAW+JPG` pairing, and cross-link deduplication database:

| Link Mode | Underlying Engine | Typical Speed | Best For |
| :--- | :--- | :--- | :--- |
| **Wi-Fi 5GHz** | SSDP discovery + encrypted handshake (`/cam.cgi` & UPnP CDS) | 5GHz Wireless | Cable-free shooting on the go; supports **SD1 / SD2 slot switching**, heartbeat reconnect, and anti-wedge `:50001` preview isolation |
| **USB Auto** | Apple `ImageCaptureCore` + iOS 17+ direct MSC fast-path | ~60 – 130 MB/s | **Zero-prompt auto-discovery** when plugging in a `PC(Storage)` Lumix camera or USB-C SD reader |
| **USB Storage** | `UIDocumentPicker` security-scoped direct `DCIM/` read | **~150 – 260 MB/s** | **Heavy RAW shoots**: direct UHS-II reader throughput, zero camera battery drain, unrestricted dual-slot switching |

### 2. User-First 6-Tier Preemptive Scheduler
- **Instant Full-Screen Preview**: Opening any photo registers an exclusive `.preview` demand token that synchronously pauses/cancels off-screen thumbnails and background catalog paging so 100% of camera bandwidth serves the photo in front of you.
- **Two-Tier Thumbnails + Two-Level Cache**: Grid cells fetch compact `240px` thumbnails (`DT*.JPG` on Wi-Fi, 64 KB header reads on USB), backed by isolated **RAM caches (36 MB grid + 96 MB preview)** and a configurable **Disk LRU cache (default 100 MB, 0–500 MB & custom)** for **0–1 ms** repeat opens.
- **Direct `.RW2` Tag `0x002E` Seek & Portrait EXIF Fix**: Parses Panasonic `.RW2` (TIFF magic `0x0055`) IFD0 Tag `0x002E` (`JpgFromRaw`) directly to extract crisp embedded previews without invoking heavy RawCamera demosaicing, and deterministically parses binary IFD0 Orientation (`0x0112`) so portrait thumbnails are never sideways.

### 3. Decoupled Streaming Pipeline & Lossless RAW+JPG Pairing
- **4 MB Page-Aligned POSIX Streaming** (`FastFileStreamer`) paired with a bounded staging queue (`capacity: 4`) and **PhotoKit micro-batch transactions** (up to 5 photos per `performChanges`, cutting `assetsd` SQLite/IPC overhead by **4–6×**).
- **Single-Asset RAW+JPG Merging**: Combines paired files cleanly into one `PHAsset` (`.photo` = JPG, `.alternatePhoto` = `.RW2` `com.panasonic.rw2-raw-image`) while preserving EXIF, capture date, and original filenames (`Pxxxxxxx.JPG` / `Pxxxxxxx.RW2`).
- **SD Card Safety Guarantee**: External volumes strictly enforce `shouldMoveFile = false` — originals on your SD card are never altered or deleted.
- **Smart Culling & Destination Albums**: Filter by `All / Unimported / JPG / RAW / RAW+J`, one-tap **Select Unimported**, choose `RAW + JPG / JPG Only / RAW Only`, and file into a dedicated `LumixFast` album, shared `LUMIX Lab` album, or System All Photos.

### 4. LUMIX Lab-Style Imported Library & Native iOS 26 Liquid Glass
- **Imported Library Tab**: Date-grouped gallery with crisp **top-right** `RAW` / `RAW+JPG` badges detected via `PHAssetResource`, plus a dark full-screen 5× zoom viewer with live Liquid Glass EXIF HUD (camera, focal length, aperture, shutter, ISO), favorite, share, and delete.
- **Genuine iOS 26 Liquid Glass**: Links against the iOS 26+ SDK (Xcode 26+) for real `UIGlassEffect`, `.glass()` / `.prominentGlass()` controls, and feathered scroll-edge scrims, with graceful system material fallback on iOS 17–18 and zero glass overhead on scrolling cells for locked **120Hz ProMotion** fluidity.
- **Built-in Collapsible Debug Log Drawer**: Inspect live `ALL / WRN / ERR` protocol and `[Perf]` telemetry logs directly on-device without Xcode.

---

## ⚖️ Comparison

| Feature | **LumixFast** | LUMIX Sync / Lab | iOS Photos Import |
| :--- | :---: | :---: | :---: |
| **Wi-Fi 5GHz + Dual SD1/SD2 Switching** | ✅ Anti-wedge + isolated preview | ✅ Prone to stalls | ❌ Not supported |
| **USB-C 10Gbps Camera + UHS-II Card Reader** | ✅ Dual-engine up to ~260 MB/s | ❌ Wireless-centric | ⚠️ No RAW filter / speed HUD |
| **Single-Asset RAW+JPG Merging & EXIF** | ✅ Original filenames preserved | ⚠️ Sometimes split/resized | ✅ Basic |
| **Smart Format Filters & Select Unimported** | ✅ One-tap cross-link dedup | ⚠️ Limited | ❌ Basic |
| **Instant Grid (64KB EXIF / RW2 0x002E)** | ✅ 0–1 ms cache · 120Hz | ⚠️ Slow thumbnails | ⚠️ Heavy decode |
| **Native iOS 26 Liquid Glass + Live MB/s** | ✅ Pure Swift 6 UIKit | ❌ Non-native chrome | ⚠️ No speed HUD |
| **Free, Open Source, Zero Tracking, Mac-Free Build** | ✅ 100% local & open | ❌ Proprietary | ✅ Built-in |

---

## 🧠 Architecture & Performance

```mermaid
flowchart LR
    subgraph Sources["Unified CameraPhotoSource"]
        W["Wi-Fi 5GHz\nSSDP + XOR Handshake\nLumixCommandActor\n:50001 Isolated Lanes"]
        U1["USB Auto\nImageCaptureCore\niOS 17+ Direct MSC URL"]
        U2["USB External Volume\nUIDocumentPicker\n4MB POSIX Streamer"]
    end

    subgraph Scheduler["User-First Preemption & Decoding"]
        P["PriorityDemandController\nP60 Transfer > P50 Preview\n> P40 Visible > Background"]
        C["InFlightImageCoalescer\nDedup + Dynamic Promote"]
        D["ImageThumbnailCache\n64KB EXIF / RW2 0x002E\nRAM + Disk LRU"]
    end

    subgraph Pipeline["Decoupled TransferCoordinator"]
        Q["BoundedStagingBuffer\nCapacity ×4"]
        PK["PhotoLibraryImporter\nMicro-Batch ×5\nJPG(.photo) + RW2(.alternatePhoto)"]
        DB["ImportHistoryStore\nCross-Link Dedup Key"]
    end

    W & U1 & U2 --> P --> C --> D
    W & U1 & U2 --> Q --> PK --> DB
```

---

## 📷 Camera Setup

> [!IMPORTANT]
> **One-time setup on your Lumix camera before USB-C direct connection** (tested on DC-S5M2 firmware 3.74):
> 1. Menu: **Setup (Wrench) → `IN/OUT` → `USB`**
> 2. **`USB Power Supply`** → **`OFF`** (prevents USB-PD negotiation loops or accessory power warnings due to iPhone's 4.5W USB-C output limit)
> 3. **`USB Mode`** → **`PC(Storage)`** (do not use `PC(Tether)` or `LUMIX Flow`)
> 4. Use a **USB 3.0 / 3.2 (5Gbps / 10Gbps) data cable** (standard charging cables cap out at USB 2.0 ~35 MB/s)

- **Wi-Fi 5GHz**: Start the camera's Wi-Fi hotspot (`192.168.54.1` by default, customizable in the top-left menu) → join from iPhone → tap **Connect** and approve on the camera screen once.
- **Maximum Speed (~150–260 MB/s)**: Insert your SD card into a **USB-C UHS-II card reader** → auto-detected via **USB Auto** or open directly via **USB Storage** for zero camera battery drain and full dual-slot flexibility.

For deep USB hardware benchmarks and protocol notes, see [`docs/usb-research.md`](docs/usb-research.md).

---

## 🛠️ Build & Install

**No paid Apple Developer Program membership or restricted entitlements required.** A free Personal Team Apple ID works with every feature (Wi-Fi, USB `ImageCaptureCore`, External Volumes, and PhotoKit).

### Option 1: Direct `.ipa` Download (No Unzip, No Mac Required)

1. Download the latest timestamped unsigned `.ipa` (`LumixFast-YYYYMMDD-HHMM-unsigned.ipa`, UTC+8) directly from the rolling `latest` GitHub Release (automatically rebuilt with **Xcode 26+ / iOS 26 SDK** on every code push — **raw `.ipa`, no `.zip` extraction needed**):
   - 👉 **[Open Latest Release to Download `.ipa`](https://github.com/LingHunHuaShi/lumix-fast/releases/latest)**
2. Sideload directly onto your iPhone with **Sideloadly**, **AltStore**, or **SideStore** (free Apple ID supported).
3. You can also trigger manual builds anytime via [Actions → Build iOS Unsigned IPA](https://github.com/LingHunHuaShi/lumix-fast/actions/workflows/build-ios.yml) (each run's Summary includes the direct `.ipa` link).

### Option 2: macOS + Xcode 26
```bash
brew install xcodegen
xcodegen generate
open LumixFast.xcodeproj
```
Select your Signing Team, connect your iPhone, and run using the **Release** configuration for full transfer speed.

### Option 3: Windows 11 + WSL2 + `xtool` (24s Local Builds Without a Mac)
Full automation scripts live in `scripts/` — see [`docs/wsl-xtool-setup.md`](docs/wsl-xtool-setup.md) for the complete walkthrough.

---

<div align="center">

If **LumixFast** accelerates your Panasonic Lumix workflow, consider giving the repo a ⭐ **Star**!

Made with ❤️ for Panasonic Lumix Photographers

</div>

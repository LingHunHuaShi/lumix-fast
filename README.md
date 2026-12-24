<div align="center">

<img src="docs/assets/app-icon.png" width="128" height="128" alt="LumixFast App Icon" />

# LumixFast

**专为松下 Lumix 相机打造的原生 iOS 极速传图与 RAW+JPG 图库引擎**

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
  <strong>简体中文</strong> &nbsp;·&nbsp; <a href="README.en.md">English</a>
</p>

<p>
  <a href="#-宣传片预览">宣传片</a> &nbsp;·&nbsp;
  <a href="#-核心特性">核心特性</a> &nbsp;·&nbsp;
  <a href="#-对比同类方案">方案对比</a> &nbsp;·&nbsp;
  <a href="#-性能与架构设计">性能架构</a> &nbsp;·&nbsp;
  <a href="#-相机端推荐设置">相机设置</a> &nbsp;·&nbsp;
  <a href="#-构建与安装无-mac-亦可">安装构建</a>
</p>

<br />

<img src="docs/assets/hero-showcase.png" width="100%" alt="LumixFast — 蓝牙自动开热点、USB-C 260 MB/s 流式导入与原生 iOS 26 图库" />

</div>

---

## ✨ 为什么做 LumixFast？

松下全画幅（如 DC-S5M2 / S9 / G9II / GH7 / S1II 等 Lumix 机身）拍出的每一组 `RAW + JPG` 体积常在 **40–55 MB**。在实际外拍与旅拍场景中，传统传图方式往往痛点明显：

- **无线连接繁琐且易卡死**：手动进相机菜单开 Wi-Fi 步骤多；老协议 `:50001` 内置 HTTP 服务在并发缩略图或 Keep-Alive 复用下极易阻塞超时，点开大图还要排队等缩略图。
- **有线高速潜能被埋没**：USB-C 10Gbps 机身与 UHS-II 读卡器具备 **150–260 MB/s** 的连续读速，却缺少专门针对 Lumix 目录与 `RAW+JPG` 合并优化的原生客户端。
- **RAW 管理与浏览体验割裂**：原片导入相册后容易拆散、丢文件名、找不到哪张含 RAW，甚至出现竖拍缩略图倒置或缺少顺手的网格缩放与视频筛选。

**LumixFast** 从零使用 **纯原生 Swift 6 + UIKit** 打造，**零第三方重型依赖**，针对松下 **LUMIX Lab 蓝牙自动开热点协议**、旧版 Wi-Fi 协议以及 iOS 底层 USB/PhotoKit I/O 管线深度调优，让「蓝牙一键唤醒 → 选图预览 → 极速入库 → 已导入检视」全程丝滑如系统原生「照片」。

---

## 🎬 宣传片预览

<div align="center">

<img src="docs/assets/promo-preview.gif" width="92%" alt="LumixFast 60 秒官方宣传片精彩片段" />

<br />

> 📺 **完整版 60 秒 1080p 60fps 立体声宣传片**：[`docs/assets/lumixfast-promo.mp4`](docs/assets/lumixfast-promo.mp4)（含中文 AI 解说、120 BPM 现代电子 BGM 与快门 / Liquid Glass 交互音效）

<details>
<summary>🖼️ 点击展开高清宣传片封面与完整下载链接</summary>
<br />
<a href="docs/assets/lumixfast-promo.mp4">
  <img src="docs/assets/video-poster.png" width="88%" alt="观看 LumixFast 60 秒 1080p60 宣传片" />
</a>
</details>

</div>

---

## 🚀 核心特性

### 1. 四引擎统一传输架构：蓝牙自动开 Wi-Fi + 旧版直连 + USB-C 双引擎
在统一的 [`CameraPhotoSource`](Sources/LumixFast/Models/CameraModels.swift) 协议下无缝整合无线与有线链路，**共用同一套日期分组相册、RAW+JPG 配对与跨链路去重库**：

| 传输路径 | 底层引擎 | 典型速率 | 适用场景与亮点 |
| :--- | :--- | :--- | :--- |
| **Wi-Fi 蓝牙自动（LUMIX Lab · 推荐）** | `CoreBluetooth` (`1FE71B85`) + HTTPS `:443` JSON REST + TLS 证书指纹校验 | 5GHz 无线高速 | 兼容 **S5M2 / S5M2X / S9 / G9II / GH7 / S1II** 等机身：**首次配对后开机自动连蓝牙，一键远程开启 5GHz/2.4GHz 机内热点**（免进相机菜单），支持 **SD1/SD2 切卡**、断连自动 `wifioff`；双轨适配付费签名与**免费侧载 / LiveContainer** |
| **Wi-Fi 手动直连（旧机型兼容）** | SSDP 发现 + XOR 加密握手 (`/cam.cgi` & UPnP CDS) + `:50001` 隔离下载 | 5GHz 无线满速 | 兼容 S5 / GH6 等全系老机型；支持双卡槽切换、自定义 IP 与防卡死独立预览通道 |
| **USB-C 自动发现** | Apple `ImageCaptureCore` + iOS 17+ 直读快速通道 | ~60 – 130 MB/s | 插上 USB-C 线或读卡器自动识别，兼容 `PC(Storage)` 机身直连与读卡器 |
| **USB-C 选目录直读** | `UIDocumentPicker` 安全作用域直读 `DCIM/` | **~150 – 260 MB/s** | **大量 RAW 导出首选**：直读 UHS-II 读卡器或 `LUMIX` 存储卷，零相机耗电、双卡槽自由切换 |

### 2. Apple「照片」级原生 iOS 26 界面与高效交互
- **三栏原生架构（`传输` / `相册` / `设置`）**：
  - **传输**：连接前提供极简 Wi-Fi / USB-C 双入口与步骤进度条，详细相机菜单/USB/VPN 排障收纳至右上角 **`?`** 原生半屏 Sheet；连上后直接进入相机传图网格。
  - **相册**：聚合浏览 `LumixFast`、`LUMIX Lab` 及系统相册，自动识别 `RAW` / `RAW+J` / 视频原片。
  - **设置**：采用 Apple 设置标准 29×29 圆角图标徽章，统一管理 Wi-Fi 模式、已配对蓝牙相机、导入目标相册、缓存上限与独立的 **`Debug 日志`** 页面（彻底移除底部常驻抽屉）。
- **满宽直角网格 + 拍摄日期分组 + 双指捏合缩放**：
  - 传输页与相册页均采用 Apple 照片风格的 **满宽直角 + `1.5pt` 极细间距**，按 **`今天` / `昨天` / `M月d日` / `yyyy年M月d日`** 自动分组，选择模式下支持一键 **`全选当天` / `取消当天`**。
  - 支持 **双指捏合平滑切换 `1 / 2 / 4（默认）/ 8` 列**（带焦点锚定、轻触感反馈与防连跳冷却，`8` 列总览自动隐藏角标文字），并可在菜单切换 **方形网格 / 原比例网格**。
- **全原生 Popup 菜单与统一筛选**：
  - 零顶部堆叠横条与分段控件；双页统一支持 **`全部 / RAW / JPEG / 视频`** 四项格式筛选，传输页额外提供可自由叠加的 **`仅显示未导入`** 独立开关（如一键筛「未导入 + RAW」或「未导入 + 视频」）。
- **真·iOS 26 Liquid Glass 克制运用**：
  - 严守 Apple iOS 26 HIG：Liquid Glass 仅用于导航栏、单行 `56pt` 悬浮传输胶囊与 `54pt` 全屏预览工具栏，内容卡片与高速滚动网格零实时玻璃开销，稳跑 **120Hz ProMotion**，并在 iOS 17–18 自动降级系统材质。

### 3. 「用户眼前第一优先」6 级抢占调度 & 端到端视频支持
- **零等待全屏预览**：点开任意照片瞬间触发 `.preview` 需求令牌，同步暂停并取消滚出屏幕的缩略图与后台翻页，把 100% 相机带宽让给眼前这一张。
- **双级缩略图 + 双级缓存**：列表网格拉取 `240px` 小图（Wi-Fi 对应原生小缩略图，USB 仅读 64 KB 头部），配合 **RAM 隔离缓存 + 可调容量 Disk LRU 磁盘缓存（默认 100 MB，支持 0–4096 MB 自定义）**，二次打开 **0–1 ms 瞬时出图**。
- **直击 `.RW2` 内嵌预览，杜绝竖拍倒置**：纯 Swift 二进制解析松下 `.RW2`（TIFF Magic `0x0055`）IFD0 Tag `0x002E`（`JpgFromRaw`）与 `0x0112` Orientation，跳过耗时 10 倍的 RawCamera 全解并彻底修复竖拍倒置。
- **端到端视频体验**：支持 LUMIX Lab 视频时长角标、USB 选目录 `AVAssetImageGenerator` 视频首帧抽图、四链路原片导入，以及已导入相册内原生 **`AVPlayerViewController`** 播放与视频分享。

### 4. 解耦流水线与无损 RAW+JPG 合并入库
- **4 MB 页对齐 POSIX 流式读写**（[`FastFileStreamer`](Sources/LumixFast/Storage/MediaTaskScheduler.swift)）配合有界暂存队列与 **PhotoKit 微批量事务**（单次最多合并提交 5 项，将 `assetsd` SQLite/IPC 开销降低 **4–6 倍**），连导数百张 RAW 依然内存平稳、不掉速。
- **自动合并 RAW+JPG 为单条系统相册资产**：严格遵循 JPG 为主资源（`.photo`）、RW2 为附属资源（`.alternatePhoto`）规范，完整保留原始 EXIF、拍摄时间与文件名（`Pxxxxxxx.JPG` / `Pxxxxxxx.RW2`）。
- **外置存储安全红线**：直读 SD 卡时绝不修改或删除原卡上的任何文件。
- **原生 `.medium()` EXIF 详情面板**：全屏预览点击 `ⓘ` 或上滑即可查看焦段、光圈、快门、ISO、相机/镜头型号、分辨率与文件体积，无需遮挡照片画面。

---

## ⚖️ 对比同类方案

| 能力维度 | **LumixFast** | 官方 LUMIX Lab / Sync | iOS 系统「照片」导入 |
| :--- | :---: | :---: | :---: |
| **蓝牙自动开 5GHz 热点 + 旧版直连 + 双卡槽切换** | ✅ 免进相机菜单 + 免费侧载可用 | ✅ 依赖官方生态 | ❌ 不支持 |
| **USB-C 10Gbps 机身直连 + UHS-II 读卡器直读** | ✅ 双引擎最高 ~260 MB/s | ❌ 无高速读卡器引擎 | ⚠️ 无格式筛选与速率遥测 |
| **RAW+JPG 自动合并单条相册资产 & 保留原文件名** | ✅ 完整保留 EXIF 与原名 | ⚠️ 部分场景拆分/压缩 | ✅ 基础支持 |
| **日期分组 + `1/2/4/8` 捏合缩放 + RAW/JPEG/视频筛选** | ✅ 支持「全选当天」与叠加「仅未传」 | ⚠️ 排版与筛选受限 | ⚠️ 仅基础筛选 |
| **千张 RAW 预览流畅度（64KB / RW2 0x002E）** | ✅ 0–1ms 缓存 + 120Hz | ⚠️ 易转圈等待 | ⚠️ 易卡顿 |
| **原生 iOS 26 Liquid Glass · 原生视频播放 · EXIF Sheet** | ✅ 纯 Swift 6 UIKit 打造 | ❌ 跨平台非原生体验 | ⚠️ 无实时 MB/s |
| **免费开源 · 零云端 · 零追踪 · 支持 LiveContainer 侧载** | ✅ 100% 开源本地直连 | ❌ 闭源 | ✅ 系统内置 |

---

## 🧠 性能与架构设计

```mermaid
flowchart LR
    subgraph Sources["统一数据源 CameraPhotoSource"]
        L["LUMIX Lab Wi-Fi\nBLE 1FE71B85 自动唤醒\nHTTPS :443 + TLS 指纹"]
        W["旧版 Wi-Fi 直连\nSSDP + XOR 握手\n/cam.cgi + :50001 隔离"]
        U1["USB 自动\nImageCaptureCore\niOS 17+ 直读快通"]
        U2["USB 外置存储\nUIDocumentPicker\n4MB POSIX + AVFoundation"]
    end

    subgraph Scheduler["用户优先调度与零开销解码"]
        P["PriorityDemandController\nP60 Transfer > P50 Preview\n> P40 Visible > Background"]
        C["InFlightImageCoalescer\n请求去重 + 动态提权"]
        D["ImageThumbnailCache\n64KB EXIF / RW2 0x002E\nRAM + 可调 Disk LRU"]
    end

    subgraph Pipeline["解耦高速入库管线 TransferCoordinator"]
        Q["BoundedStagingBuffer\n有界暂存队列 ×4"]
        PK["PhotoLibraryImporter\n微批量事务 ×5\nJPG+RW2 合并 / 视频入库"]
        DB["ImportHistoryStore\n跨链路统一去重指纹"]
    end

    L & W & U1 & U2 --> P --> C --> D
    L & W & U1 & U2 --> Q --> PK --> DB
```

<details>
<summary>🔬 展开查看底层工程优化清单（面向开发者）</summary>

1. **LUMIX Lab BLE + HTTPS 双轨入网**（[`Sources/LumixFast/LumixLab/`](Sources/LumixFast/LumixLab/)）：完整实现 `INITIAL_INFORM` 4 字节密钥派生与块反转 XOR 编解码、`ACTION_MODE=0x01` 远程开启 AP、证书 SHA-256 指纹校验的 `NWConnection` 探活（避免家用路由器 `192.168.x.1:443` 误触发），无需受限 `HotspotConfiguration` Entitlement 即可在免费侧载与 LiveContainer 中顺畅运行。
2. **松下 `:50001` M-DMS-1.50 防卡死机制**（[`LumixMediaDownloader.swift`](Sources/LumixFast/WiFi/LumixMediaDownloader.swift)）：强制关闭 HTTP/1.1 Pipelining 并附加 `Connection: close`，同时将缩略图、全屏预览与原片下载隔离至独立的 `URLSession` 与 `PriorityPermitPool`。
3. **串行控制面不变量**（[`LumixCommandActor.swift`](Sources/LumixFast/WiFi/LumixCommandActor.swift)）：通过 Swift `actor` 保证永不同时向相机发送两个 `/cam.cgi` 控制请求，彻底消除相机端并发握手拒绝或会话失效。
4. **低开销实时吞吐统计**（[`TransferCoordinator.swift`](Sources/LumixFast/Storage/TransferCoordinator.swift)）：采用 `NSLock` + 均摊 $O(1)$ 滑动窗口计算实时 `MB/s` 并节流至 10 Hz 推送主线程。
5. **Swift 6 严格并发零错误**：全项目启用 `SWIFT_STRICT_CONCURRENCY: complete`，`ICCameraDeviceDelegate` 与 `AVFoundation` / `PhotoKit` 异步回调均严格满足并发隔离。

</details>

---

## 📷 相机端推荐设置

### 方式 A：Wi-Fi 蓝牙自动开热点（LUMIX Lab 机型推荐）
1. **首次蓝牙配对（仅需一次）**：打开相机电源（先划掉后台官方 LUMIX Lab 避免抢占蓝牙）→ 相机菜单 **设置（扳手）→ 蓝牙 → 蓝牙功能 → 配对 → 添加新设备** → 在 LumixFast「传输 → Wi-Fi 无线连接」点击扫描并选中相机，在机身点「是」。
2. **日常传图**：打开相机电源，LumixFast 自动连回蓝牙 → 点击 **「开启相机 Wi-Fi」** 远程唤醒热点（首次在系统 Wi-Fi 粘贴一次自动复制的密码并开启「自动加入」；之后户外自动连入、室内下拉控制中心点一下热点即可自动鉴权进相册）。
3. 若使用免费侧载 / LiveContainer 遇到热点连接卡住，请临时关闭 VPN（含 LocalDevVPN 等代理）。

### 方式 B：USB-C 有线极速直连
> [!IMPORTANT]
> **USB-C 线直连 iPhone 前请务必在相机端完成以下一次性设置**（以 Lumix S5M2 为例，其余新款机身路径类似）：
> 1. 进入菜单：**设置（扳手图标）→ `IN/OUT` → `USB`**
> 2. **`USB 供电（USB Power Supply）`** → 务必设为 **`关（OFF）`**（防止 iPhone 4.5W 对外供电上限触发 USB-PD 冲突掉线）
> 3. **`USB 模式（USB Mode）`** → 设为 **`PC(Storage)`**（请勿选择 `PC(Tether)` 或 `LUMIX Flow`）
> 4. 请使用 **USB 3.0 / 3.2（5Gbps / 10Gbps）全功能数据线**（普通纯充电线仅 480Mbps，实测上限约 35 MB/s）

- **极致速度推荐（~150–260 MB/s）**：直接将 SD 卡插入 **USB-C UHS-II 读卡器**连接 iPhone → 在「传输 → USB-C 有线连接」选择「直读 SD 卡 / 存储目录」，零相机耗电跑满读卡器带宽。
- 更多实测数据与技术细节见：[USB 有线高速传图技术调研与规范](docs/usb-research.md)。

---

## 🛠️ 构建与安装（无 Mac 亦可）

本项目**无需付费 Apple 开发者账号，也无需任何受限 Entitlement**，免费个人 Apple ID 侧载或 **LiveContainer** 即可完整使用蓝牙自动开 Wi-Fi、USB `ImageCaptureCore`、外置存储与 `PhotoKit` 全部功能。

### 方式一：直接下载 `.ipa` 安装（最简单，免解压、零本地环境）

1. 前往仓库最新 Release 页面直接下载带打包时间的未签名 `.ipa`（命名格式 `LumixFast-YYYYMMDD-HHMM-unsigned.ipa`，北京时间，每次代码更新由 GitHub Actions 使用 **Xcode 26+ / iOS 26 SDK** 自动滚动构建，已内置完整 App 图标，**下载即 `.ipa`，无需解压**）：
   - 👉 **[前往 Latest Release 直接下载最新 `.ipa`](https://github.com/LingHunHuaShi/lumix-fast/releases/latest)**
2. 使用 **LiveContainer**、**SideStore**、**AltStore** 或 **Sideloadly** 直接安装到 iPhone。
3. 如需手动触发构建或查看历史构建，可前往 [Actions → Build iOS Unsigned IPA](https://github.com/LingHunHuaShi/lumix-fast/actions/workflows/build-ios.yml)。

### 方式二：macOS + Xcode 26 本地编译

```bash
# 1. 安装 XcodeGen（如未安装）
brew install xcodegen

# 2. 生成 Xcode 工程并打开
xcodegen generate
open LumixFast.xcodeproj
```

在 Xcode 中选择你的签名 Team（Personal Team 免费账号即可），连接 iPhone 并选择 `Release` 配置运行（正式测速强烈建议使用 Release 优化构建）。

### 方式三：Windows 11（无 Mac）通过 WSL2 + `xtool` 本地极速编译

本仓库内置全套 Windows / WSL2 自动化辅助脚本（`scripts/`），支持在无 Mac 的 Windows 电脑上通过 `Swift` + `xtool` + `usbipd-win` 实现本地编译与真机安装。

详细图文步骤请参阅：[Windows WSL2 + xtool 本地编译与真机调试手册](docs/wsl-xtool-setup.md)。

```powershell
# Windows 侧：透传 iPhone 至 WSL2
.\scripts\windows-attach-iphone.ps1
```

```bash
# WSL2 Ubuntu 侧：增量同步并 Release 编译安装到真机
bash scripts/wsl-dev.sh --release
```

---

## 📁 项目结构

```text
lumix-fast/
├── Package.swift                        # SwiftPM 配置（Swift 6.0 / iOS 17+，兼容 xtool）
├── project.yml                          # XcodeGen 工程声明（CI / macOS Xcode 26 构建）
├── xtool.yml                            # xtool 跨平台打包与图标 / Bundle ID 配置
├── Resources/
│   ├── Assets.xcassets/                 # iOS AppIcon 资产目录
│   ├── AppIcon.png                      # 1024×1024 xtool 打包图标
│   └── Info.plist                       # 蓝牙 / 本地网络 / 相册权限文案与 ATS 配置
├── Sources/LumixFast/
│   ├── App/                             # AppDelegate & SceneDelegate（传输 / 相册 / 设置三 Tab）
│   ├── Models/                          # CameraPhotoSource 统一协议、筛选、视频时长与去重模型
│   ├── LumixLab/                        # LUMIX Lab BLE 握手唤醒、HTTPS :443 客户端与双轨热点入网
│   ├── WiFi/                            # 旧版 SSDP 发现、XOR 握手、/cam.cgi Actor 与 :50001 下载器
│   ├── USB/                             # ImageCaptureCore 自动发现 & ExternalVolume 直读（含视频抽帧）
│   ├── Storage/                         # 6 级调度器、4MB POSIX 流、双级缓存、PhotoKit 批量入库与图库查询
│   └── UI/                              # DesignSystem（1/2/4/8 捏合缩放、日期分组、半屏 Sheet）、连接流、网格、预览与设置
├── scripts/                             # Windows usbipd & WSL2 xtool 自动化开发脚本
├── docs/                                # USB 技术调研、WSL2 调试手册与宣传片/图标资产
└── .github/workflows/build-ios.yml      # GitHub Actions macOS Xcode 26 云端构建与 Release 发布流水线
```

---

## 🗺️ 路线图

- [x] LUMIX Lab 蓝牙自动配对、远程唤醒机内 5GHz/2.4GHz 热点与 HTTPS `:443` 传输（兼容免费侧载 / LiveContainer）
- [x] Wi-Fi 旧版直连（SSDP + 加密握手 + `:50001` 隔离通道）与双 SD 卡槽切换
- [x] USB-C 双引擎（`ImageCaptureCore` 自动发现 + `UIDocumentPicker` 外置存储直读）
- [x] 6 级用户优先抢占调度器 + 4 MB POSIX 流式管线 + PhotoKit 微批量合并 `RAW+JPG`
- [x] RAM + 可调容量 Disk LRU 双级缩略图缓存 & `.RW2` `0x002E` 快速预览提取
- [x] 原生三栏 iOS 26 UI（传输 / 相册 / 设置）、拍摄日期分组、`1/2/4/8` 双指捏合缩放与原比例/方形排版切换
- [x] 统一 `全部 / RAW / JPEG / 视频` 筛选、视频缩略图/时长、批量导入与相册原生 `AVPlayer` 播放
- [x] 独立全屏 Debug 日志页面、`.medium()` EXIF 详情表单与正式 iOS App 图标打包
- [ ] 多相机机身档案管理与实时传输统计图表
- [ ] 更多 Lumix 机型实测适配与本地化多语言支持

---

<div align="center">

如果 **LumixFast** 让你的松下拍摄工作流更快了一步，欢迎点亮右上角的 ⭐ **Star** 支持！

Made with ❤️ for Panasonic Lumix Photographers · Co-crafted with **Gemini Neon**

</div>

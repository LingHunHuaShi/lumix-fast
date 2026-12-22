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

<img src="docs/assets/hero-showcase.png" width="100%" alt="LumixFast — 三链路相册网格、246 MB/s 流式批量导入与已导入 EXIF 图库" />

</div>

---

## ✨ 为什么做 LumixFast？

松下全画幅（如 DC-S5M2 等 Lumix 机身）拍出的每一组 `RAW + JPG` 体积常在 **40–55 MB**。在实际外拍与旅拍场景中，传统传图方式往往痛点明显：

- **无线传图易卡死**：相机 `:50001` 内置 HTTP 服务在并发缩略图或 Keep-Alive 复用下极易阻塞超时；点开大图还要排队等缩略图。
- **有线高速潜能被埋没**：USB-C 10Gbps 机身与 UHS-II 读卡器具备 **150–260 MB/s** 的连续读速，却缺少专门针对 Lumix 目录与 `RAW+JPG` 合并优化的原生客户端。
- **RAW 管理与竖拍体验割裂**：原片导入相册后容易拆散、丢文件名、找不到哪张含 RAW，甚至出现竖拍缩略图倒置。

**LumixFast** 从零使用 **纯原生 Swift 6 + UIKit** 打造，**零第三方重型依赖**，针对松下 Lumix 协议与 iOS 底层 I/O 管线深度调优，让「选图 → 预览 → 极速入库 → 已导入检视」全程丝滑如系统原生相册。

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

### 1. 三链路统一架构，无线与有线自由切换
在统一的 [`CameraPhotoSource`](Sources/LumixFast/Models/CameraModels.swift#L374-L401) 协议下无缝切换三种传输方式，**共用同一套相册网格、RAW+JPG 配对与跨链路去重库**：

| 传输链路 | 底层引擎 | 典型速率 | 适用场景与亮点 |
| :--- | :--- | :--- | :--- |
| **Wi-Fi 5GHz** | SSDP 自动发现 + 加密握手 (`/cam.cgi` & UPnP CDS) | 5GHz 无线满速 | 随时随地免线选图；支持 **SD1 / SD2 卡槽切换**、心跳保活与 `:50001` 防卡死独立预览通道 |
| **USB 自动** | Apple `ImageCaptureCore` + iOS 17+ 直读快速通道 | ~60 – 130 MB/s | 插上 USB-C 线或读卡器**零弹窗自动发现**，兼容 `PC(Storage)` 机身直连与读卡器 |
| **USB 选目录** | `UIDocumentPicker` 安全作用域直读 `DCIM/` | **~150 – 260 MB/s** | **大量 RAW 导出首选**：直读 UHS-II 读卡器或 `LUMIX` 卷，零相机耗电、双卡槽自由切换 |

### 2. 「用户眼前第一优先」6 级抢占式调度
- **零等待全屏预览**：点开任意照片瞬间触发 `.preview` 需求令牌，同步暂停并取消滚出屏幕的缩略图与后台翻页，把 100% 相机带宽让给眼前这一张。
- **双级缩略图 + 双级缓存**：列表网格仅拉取 `240px` 小图（Wi-Fi 对应原生 `DT*.JPG`，USB 仅读 64 KB 头部），配合 **RAM 隔离缓存（36 MB 网格 + 96 MB 预览）+ 可调容量 Disk LRU 磁盘缓存（默认 100 MB，支持 0–500 MB 及自定义）**，二次打开实现 **0–1 ms 瞬时出图**。
- **直击 `.RW2` 内嵌预览，杜绝竖拍倒置**：纯 Swift 二进制解析松下 `.RW2`（TIFF Magic `0x0055`）IFD0 Tag `0x002E`（`JpgFromRaw`）偏移直达内嵌预览，跳过耗时 10 倍的 RawCamera 全解；并精准解析 IFD0 `0x0112` Orientation，彻底修复松下竖拍缩略图侧躺问题。

### 3. 解耦流水线与无损 RAW+JPG 合并入库
- **4 MB 页对齐 POSIX 流式读写**（[`FastFileStreamer`](Sources/LumixFast/Storage/MediaTaskScheduler.swift#L599-L690)）配合有界暂存队列（Bounded Staging）与 **PhotoKit 微批量事务**（单次最多合并提交 5 张，将 `assetsd` SQLite/IPC 开销降低 **4–6 倍**），连导数百张 RAW 依然内存平稳、不掉速。
- **自动合并 RAW+JPG 为单条系统相册资产**：严格遵循 JPG 为主资源（`.photo`）、RW2 为附属资源（`.alternatePhoto`）规范，完整保留原始 EXIF、拍摄时间与文件名（`Pxxxxxxx.JPG` / `Pxxxxxxx.RW2`）。
- **外置存储安全红线**：直读 SD 卡时强制 `shouldMoveFile = false`，**绝不修改或删除用户 SD 卡上的任何原片**。
- **精细化导出控制**：支持 `全部 / 未传 / JPG / RAW / RAW+J` 筛选、一键 `仅选未传`、`RAW + JPG / 仅 JPG / 仅 RAW` 格式选择，以及 `LumixFast` 独立相册 / `LUMIX Lab` 共用相册 / 系统相册自由归档。

### 4. LUMIX Lab 风格「已导入」图库 & iOS 26 原生 Liquid Glass
- **已导入专属标签页**：按拍摄日期自动分组，缩略图右上角清晰标注 `RAW` / `RAW+JPG` 徽标；支持聚合查看 `LumixFast`、`LUMIX Lab` 相册及系统相册。
- **沉浸式全屏 EXIF 检视器**：支持 5× 双指/双击缩放，悬浮 Liquid Glass 信息卡实时呈现机型、焦段、光圈、快门、ISO 及文件体积，支持收藏、原片分享与删除。
- **真·iOS 26 Liquid Glass 设计语言**：在 Xcode 26+ / iOS 26 SDK 下调用原生 `UIGlassEffect`、`.glass()` / `.prominentGlass()` 按钮与滚动边缘柔光遮罩，并在 iOS 17–18 优雅降级为系统材质；网格单元格严守 Apple HIG 保持零实时玻璃开销，稳跑 **120Hz ProMotion**。
- **内置可折叠 Debug 日志抽屉**：无需连接电脑即可在真机查看 `ALL / WRN / ERR` 实时协议与性能遥测日志，一键复制排错。

---

## ⚖️ 对比同类方案

| 能力维度 | **LumixFast** | 官方 LUMIX Sync / Lab | iOS 系统「照片」导入 |
| :--- | :---: | :---: | :---: |
| **Wi-Fi 5GHz 无线高速传输 + 双卡槽切换** | ✅ 独立预览通道 + 防卡死 | ✅ 易阻塞/缩略图慢 | ❌ 不支持 |
| **USB-C 10Gbps 机身直连 + UHS-II 读卡器直读** | ✅ 双引擎最高 ~260 MB/s | ❌ 仅限部分无线/受限流程 | ⚠️ 无 RAW 筛选与速率遥测 |
| **RAW+JPG 自动配对合并为单条相册资产** | ✅ 保留 EXIF & 原文件名 | ⚠️ 部分场景拆分/压缩 | ✅ 基础支持 |
| **按格式筛选（未传 / JPG / RAW / RAW+J）** | ✅ 一键「仅选未传」 | ⚠️ 筛选受限 | ❌ 仅全部/新项目 |
| **千张 RAW 预览流畅度（64KB / RW2 0x002E）** | ✅ 0–1ms 缓存 + 120Hz | ⚠️ 易转圈等待 | ⚠️ 易卡顿 |
| **iOS 26 原生 Liquid Glass & 实时 MB/s 速率** | ✅ 原生 UIKit 打造 | ❌ 跨平台/非原生玻璃 | ⚠️ 无实时速率 |
| **免费开源 · 零云端 · 零追踪 · 支持无 Mac 侧载** | ✅ 100% 开源本地直连 | ❌ 闭源 | ✅ 系统内置 |

---

## 🧠 性能与架构设计

```mermaid
flowchart LR
    subgraph Sources["统一数据源 CameraPhotoSource"]
        W["Wi-Fi 5GHz\nSSDP + 加密握手\nLumixCommandActor\n:50001 隔离下载"]
        U1["USB 自动\nImageCaptureCore\niOS 17+ 直读快速通道"]
        U2["USB 外置存储\nUIDocumentPicker\n4MB POSIX 流式读取"]
    end

    subgraph Scheduler["用户优先调度与零开销解码"]
        P["PriorityDemandController\nP60 Transfer > P50 Preview\n> P40 Visible > Background"]
        C["InFlightImageCoalescer\n请求去重 + 动态提权"]
        D["ImageThumbnailCache\n64KB EXIF / RW2 0x002E\nRAM + 可调 Disk LRU"]
    end

    subgraph Pipeline["解耦高速入库管线 TransferCoordinator"]
        Q["BoundedStagingBuffer\n有界暂存队列 ×4"]
        PK["PhotoLibraryImporter\n微批量事务 ×5\nJPG(.photo) + RW2(.alternatePhoto)"]
        DB["ImportHistoryStore\n跨链路统一去重指纹"]
    end

    W & U1 & U2 --> P --> C --> D
    W & U1 & U2 --> Q --> PK --> DB
```

<details>
<summary>🔬 展开查看底层工程优化清单（面向开发者）</summary>

1. **松下 `:50001` M-DMS-1.50 防卡死机制**（[`LumixMediaDownloader.swift`](Sources/LumixFast/WiFi/LumixMediaDownloader.swift)）：强制关闭 HTTP/1.1 Pipelining 并附加 `Connection: close`，同时将缩略图、全屏预览与原片下载隔离至独立的 `URLSession` 与 `PriorityPermitPool`。
2. **串行控制面不变量**（[`LumixCommandActor.swift`](Sources/LumixFast/WiFi/LumixCommandActor.swift)）：严格通过 Swift `actor` 保证永不同时向相机发送两个 `/cam.cgi` 控制请求，彻底消除相机端并发握手拒绝或会话失效。
3. **无锁/低开销实时吞吐统计**（[`TransferCoordinator.swift`](Sources/LumixFast/Storage/TransferCoordinator.swift)）：采用 `NSLock` + 均摊 $O(1)$ 滑动窗口计算实时 `MB/s` 并节流至 10 Hz 推送主线程，杜绝每个数据分块派生 `Task` 引发的调度抖动。
4. **Swift 6 严格并发零警告**：全项目启用 `SWIFT_STRICT_CONCURRENCY: complete`，`ICCameraDeviceDelegate` 全部 13 个 `@required` 回调均正确声明 `nonisolated`。

</details>

---

## 📷 相机端推荐设置

> [!IMPORTANT]
> **USB-C 线直连 iPhone 前请务必在相机端完成以下一次性设置**（以 Lumix S5M2 为例，其余新款 Lumix 机身路径类似）：
> 1. 进入菜单：**设置（扳手图标）→ `IN/OUT` → `USB`**
> 2. **`USB 供电（USB Power Supply）`** → 务必设为 **`关（OFF）`**（防止 iPhone 4.5W 对外供电上限触发 USB-PD 冲突掉线或耗干手机电量）
> 3. **`USB 模式（USB Mode）`** → 设为 **`PC(Storage)`**（请勿选择 `PC(Tether)` 或 `LUMIX Flow`）
> 4. 请使用 **USB 3.0 / 3.2（5Gbps / 10Gbps）全功能数据线**（普通纯充电线仅 480Mbps，实测上限仅 ~35 MB/s）

- **无线 Wi-Fi 5GHz**：开启相机 Wi-Fi 热点（默认 `192.168.54.1`，可在 App 左上角菜单自定义 IP）→ iPhone 连入热点 → 在 LumixFast 点击「连接」，首次连接在相机屏幕点「是」确认即可。
- **极致速度推荐（~150–260 MB/s）**：直接将 SD 卡插入 **USB-C UHS-II 读卡器**连接 iPhone → 自动识别或切换至「USB 选目录」选中存储卡卷，即可零相机耗电、双卡槽无限制跑满读卡器带宽。

更多实测数据与技术细节见：[USB 有线高速传图技术调研与规范](docs/usb-research.md)。

---

## 🛠️ 构建与安装（无 Mac 亦可）

本项目**无需付费 Apple 开发者账号，也无需额外特殊 Entitlement**，免费个人 Apple ID 侧载即可完整使用 Wi-Fi、USB `ImageCaptureCore`、外置存储与 `PhotoKit` 全部功能。

### 方式一：直接下载 `.ipa` 安装（最简单，免解压、零本地环境）

1. 前往仓库最新 Release 页面直接下载带打包时间的未签名 `.ipa`（命名格式 `LumixFast-YYYYMMDD-HHMM-unsigned.ipa`，北京时间，每次代码更新由 GitHub Actions 使用 **Xcode 26+ / iOS 26 SDK** 自动滚动替换，**下载即 `.ipa`，无需解压**）：
   - 👉 **[前往 Latest Release 直接下载最新 `.ipa`](https://github.com/LingHunHuaShi/lumix-fast/releases/latest)**
2. 在 Windows / macOS 上使用 **Sideloadly**、**AltStore** 或 **SideStore** 直接拖入该 `.ipa` 签名安装到 iPhone。
3. 如需手动触发构建或查看历史版本，可前往 [Actions → Build iOS Unsigned IPA](https://github.com/LingHunHuaShi/lumix-fast/actions/workflows/build-ios.yml)（每次运行的 Summary 页面同样附带免解压直链）。

### 方式二：macOS + Xcode 26 本地编译

```bash
# 1. 安装 XcodeGen（如未安装）
brew install xcodegen

# 2. 生成 Xcode 工程并打开
xcodegen generate
open LumixFast.xcodeproj
```

在 Xcode 中选择你的签名 Team（Personal Team 免费账号即可），连接 iPhone 并选择 `Release` 配置运行（正式测速强烈建议使用 Release 优化构建）。

### 方式三：Windows 11（无 Mac）通过 WSL2 + `xtool` 本地 24 秒极速编译

本仓库内置全套 Windows / WSL2 自动化辅助脚本（`scripts/`），支持在无 Mac 的 Windows 电脑上通过 `Swift 6.4` + `xtool` + `usbipd-win`（或端口转发）实现本地编译与真机安装。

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
├── xtool.yml                            # xtool 跨平台打包与 Bundle ID 配置
├── Resources/
│   └── Info.plist                       # 权限文案、Local Network / Bonjour 与 ATS 配置
├── Sources/LumixFast/
│   ├── App/                             # AppDelegate & SceneDelegate（相机 + 已导入双 Tab）
│   ├── Models/                          # CameraPhotoSource 统一协议、状态与去重模型
│   ├── WiFi/                            # SSDP 发现、XOR 加密握手、/cam.cgi 串行 Actor 与 :50001 下载器
│   ├── USB/                             # ImageCaptureCore 自动发现引擎 & ExternalVolume 直读引擎
│   ├── Storage/                         # 6 级调度器、4MB POSIX 流、双级缓存、PhotoKit 批量入库与图库查询
│   └── UI/                              # iOS 26 Liquid Glass 设计系统、相册网格、悬浮传输条、EXIF 预览与 Debug 抽屉
├── scripts/                             # Windows usbipd & WSL2 xtool 自动化开发脚本
├── docs/                                # USB 技术调研、WSL2 调试手册与宣传片/视觉资产
└── .github/workflows/build-ios.yml      # GitHub Actions macOS Xcode 26 云端构建流水线
```

---

## 🗺️ 路线图

- [x] Wi-Fi 5GHz SSDP 发现、加密握手、双 SD 卡槽切换与 `:50001` 隔离通道
- [x] USB-C 双引擎（`ImageCaptureCore` 自动发现 + `UIDocumentPicker` 外置存储直读）
- [x] 6 级用户优先抢占调度器 + 4 MB POSIX 流式管线 + PhotoKit 微批量合并 `RAW+JPG`
- [x] RAM + 可调容量 Disk LRU 双级缩略图缓存 & `.RW2` `0x002E` 快速预览提取
- [x] LUMIX Lab 风格「已导入」图库、右上角 `RAW/RAW+JPG` 标记与完整 EXIF HUD
- [x] iOS 26 原生 Liquid Glass 视觉升级与 GitHub Actions Xcode 26 云端构建
- [ ] 视频（`.MP4` / `.MOV`）高速预览与批量导入增强
- [ ] 多相机机身档案与实时传输统计图表
- [ ] 支持更多 Lumix 机型测试反馈与本地化多语言适配

---

<div align="center">

如果 **LumixFast** 让你的松下拍摄工作流更快了一步，欢迎点亮右上角的 ⭐ **Star** 支持！

Made with ❤️ for Panasonic Lumix Photographers

</div>

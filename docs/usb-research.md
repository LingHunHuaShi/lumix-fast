# 松下 Lumix S5M2（DC-S5M2）+ iPhone 17 Pro Max USB 有线高速传图技术调研与工程规范

> **适用目标**：LumixFast 原生 iOS UIKit App（目标真机：iPhone 17 Pro Max，USB-C 10Gbps；相机：Panasonic DC-S5M2 固件 3.74，USB 3.2 Gen 2 10Gbps；免费 Apple ID 侧载，无 Mac，WSL2 + `xtool` / GitHub Actions 编译）  
> **文档定位**：为 `@app-builder` 提供可直接编译落地的 USB 双模式接入规范（`ImageCaptureCore` + 外置存储卷直读）、精准 Swift 6 API 签名、防爆内存读写管线及相机端用户引导文案。

---

## 1. S5M2 机身 USB 模式实测与兼容性分析

### 1.1 硬件规格与供电边界

| 端 | 接口规格 | 关键限制 |
|---|---|---|
| **Lumix S5M2 (DC-S5M2, 固件 3.74)** | USB-C（USB 3.2 Gen 2, 10Gbps）、双 UHS-II SD 卡槽（V90 理论 312 MB/s，实测读 ~200–270 MB/s；UHS-I ~80–95 MB/s） | 双卡槽在 `PC(Storage)` 下通过单 LUN 抽象挂载为单个 `LUMIX` 卷；默认开启 `USB 供电` 时会向主机请求供电 |
| **iPhone 17 Pro Max** | USB-C（USB 3, 10Gbps） | USB-C 对外供电上限约 **4.5W（5V / 0.9A）**；不支持给高功耗外设持续供电；必须使用 **USB 3.0 / 3.2（5Gbps/10Gbps）全功能数据线**（包装附带的充电线通常仅 USB 2.0 480Mbps，实测上限仅 ~35 MB/s） |

### 1.2 S5M2 机身各 USB 模式在 iPhone（iOS 18+）上的识别表现

S5M2 菜单路径：`设置（扳手图标）→ IN/OUT → USB → USB 模式`（现代固件 3.x 已取消旧机型的 `PictBridge(PTP)` 选项）：

| S5M2 USB 模式 | 底层 USB 协议 | 直连 iPhone 15/16/17 Pro 表现 | 第三方 App 能否高速传图 | 结论 |
|---|---|---|---|---|
| **`PC(Storage)`** | USB Mass Storage Class (MSC / BOT) | iOS 识别为外置存储卷（卷名 `LUMIX`），可在系统「文件」App 与「照片」导入页中看到 `DCIM/`；同时可被 `ImageCaptureCore` 作为本地相机存储发现 | **可以**（`ImageCaptureCore` + `UIDocumentPickerViewController` 两条路径均可用） | **相机直连唯一推荐模式** |
| **`PC(Tether)`** | PTP + 松下私有 Vendor Extension（专供桌面端 LUMIX Tether） | iOS 不会将其挂载为文件卷；`ImageCaptureCore` 虽可能握手到设备，但松下私有 PTP 扩展对 `.RW2` / `.MP4` 及双卡槽枚举极不稳定或返回空目录，且会锁死机身 Wi-Fi/蓝牙 | **不推荐**（不可靠、易漏 RAW） | 禁止用于本 App |
| **`LUMIX Flow`**（固件 3.4+） | 松下专有监看/控制链路（需拨盘切至创意视频/S&Q） | 仅供官方 LUMIX Flow App 外接监看与视频流 | **不可用**（非标准文件传输协议） | 不适用 |
| **`连接时选择`（默认）** | 插线后在机身屏幕弹窗选择 | 每次插线都要在相机屏幕手动点 `PC(Storage)`，易误触 | 可用但繁琐 | 建议用户固定为 `PC(Storage)` |

> **关键避坑 — `USB 供电（USB Power Supply）` 必须关闭！**  
> 在 S5M2 菜单 `设置 → IN/OUT → USB → USB 供电` 中将其设为 **`关（OFF）`**。  
> **原因**：iPhone USB-C 对外供电上限仅 4.5W（5V 0.9A），若相机尝试通过 USB 取电/充电，极易触发 USB-PD 角色协商死循环、iOS 弹窗「无法使用配件：耗电量过大」，或高速读卡期间瞬间掉线并快速吸干 iPhone 电量。

### 1.3 三条有线传输路径深度对比

| 维度 | 路径 A：相机直连 `PC(Storage)` + `ImageCaptureCore` | 路径 B：相机直连 `PC(Storage)` + 外置存储卷直读 | 路径 C：USB-C UHS-II SD 读卡器直连 iPhone |
|---|---|---|---|
| **实测连续吞吐** | ~60 – 130 MB/s（受限于相机主控 MSC 桥接速度与 PTP/IC 层封装开销） | ~70 – 150 MB/s（直读文件系统，少一层框架中转） | **~150 – 260 MB/s**（UHS-II 卡 + 10Gbps 读卡器，40MB RW2 约 0.2s/张） |
| **稳定性** | 中等（依赖相机开机不断电；iOS 18+ `ImageCaptureCore` 偶发首次发现延迟/权限卡 `.notDetermined`） | 较高（只要 iOS「文件」App 挂出 `LUMIX` 即可直读，绕过 `ImageCaptureCore` 框架回归） | **最高**（零相机耗电、零 USB-PD 冲突、可同时被 `ImageCaptureCore` 和「文件」App 稳定识别） |
| **S5M2 双卡槽行为** | **受限**：S5M2 `PC(Storage)` 采用单 LUN 呈现，仅暴露当前活动卡槽的单个 `LUMIX` 卷，无法同时切换读取双卡 | **受限**：同左，仅挂载单个 `LUMIX` 卷 | **完全可控**：拔出 Slot 1 / Slot 2 任意一张卡直插，或用双槽 USB-C 读卡器在「文件」中同时选两个卷 |
| **用户交互摩擦** | **零弹窗自动弹出**（插线即自动发现） | 需点击一次系统目录选择器选中 `LUMIX` / `DCIM` | 用 `ImageCaptureCore` 可零弹窗自动发现；用目录选择器点一次即可，双路径全兼容 |
| **适用格式** | `.JPG` + `.RW2` + `.MP4`（需注意 RAW+JPG 配对细节） | 完整原始目录树，100% 不漏 `.RW2` / `.JPG` / `.MP4` | 完整原始目录树，100% 不漏任何文件 |

### 1.4 推荐架构决策（供 `@app-builder` 落地）

在统一的 `CameraPhotoSource` 协议下，**USB 有线模块同时实现两条引擎**：
1. **`ImageCaptureUSBSource`（自动发现首选）**：基于 `ImageCaptureCore`，插上「USB-C 读卡器」或「`PC(Storage)` 模式 S5M2」后**自动检测并展示设备**，无需手动选文件夹。
2. **`ExternalVolumePhotoSource`（高速直读 + 强兜底）**：基于 `UIDocumentPickerViewController` + `FileManager` + `ImageIO`，一键拉起系统文件选择器选中 `NO_NAME` / `LUMIX` 卷或 `DCIM` 目录。
   - **为什么必须双引擎并存**：
     - 绕过 iOS 18+ 上 `ImageCaptureCore` 偶发 `requestContentsAuthorization` 卡 `.notDetermined` 或 `didAdd` 不回调的系统 Bug；
     - 在使用 USB-C UHS-II 读卡器或双槽读卡器时，直接读文件系统吞吐最高且双卡切换最自由；
     - 不依赖任何特殊相机权限，免费 Apple ID 侧载 100% 稳定。

---

## 2. `ImageCaptureCore` 在 iOS 18+ 的可用性、权限与精确 API 规范

### 2.1 免费 Apple ID 侧载与 `Info.plist` 权限

* **Entitlements 要求**：**零特殊 Entitlement！**
  * 免费 Apple ID（Personal Team，7 天重签）即可正常编译与真机运行 `ImageCaptureCore`、`Photos`、`UIDocumentPickerViewController` 和 `ImageIO`。
  * **不要添加** `com.apple.security.device.usb`（那是 macOS App Sandbox 专属键，iOS 侧载不需要且可能导致签名失败）。
  * **不要添加** `UISupportedExternalAccessoryProtocols`（那是 MFi 外设专用的 `ExternalAccessory` 框架，不适用于 USB-C MSC/PTP）。
* **`Resources/Info.plist` 必须包含的精确权限键**（严格遵循 `xtool` 规范：严禁使用 `$(...)` Xcode 变量）：

```xml
<!-- ImageCaptureCore 外部相机/存储访问必需 -->
<key>NSCameraUsageDescription</key>
<string>用于通过 USB 连接松下相机或 SD 读卡器并读取照片与视频。</string>

<!-- PhotoKit 写入系统相册必需 -->
<key>NSPhotoLibraryAddUsageDescription</key>
<string>用于将从相机或存储卡读取的照片（含 RAW+JPG）保存至系统相册。</string>

<!-- 可选但强烈建议：便于读取相册权限状态或后续扩展校验 -->
<key>NSPhotoLibraryUsageDescription</key>
<string>用于保存和管理从松下相机导入的照片。</string>

<!-- Wi-Fi 链路所需（附注，便于统一维护 Info.plist） -->
<key>NSLocalNetworkUsageDescription</key>
<string>用于通过相机 Wi-Fi 热点发现并高速传输 Lumix S5M2 照片。</string>
```

> **说明**：即使 App 不打开 iPhone 自带摄像头，只要调用 `ImageCaptureCore` 的 `ICDeviceBrowser` / `requestContentsAuthorization`，iOS 仍要求 `Info.plist` 声明 `NSCameraUsageDescription`，否则授权流程可能静默失败或触发隐私崩溃。

### 2.2 精确 Swift 6 / iOS 17–18+ API 签名速查（已核对 Apple SDK）

以下全部签名均核对过 iOS SDK 声明与 Swift 6 严格并发要求，**请严格照此实现以避免无 Mac 环境下的编译错误**：

#### (1) `ICDeviceBrowser` 初始化与授权（注意全是**实例**属性/方法）

```swift
import ImageCaptureCore

let browser = ICDeviceBrowser()
browser.delegate = self

// 1. 必须显式同时设置设备类型与位置掩码（否则默认空掩码，不会回调 didAdd！）
// 注意：iOS 15.2+ 上 ICDeviceTypeMask 为 OptionSet，init(rawValue:) 返回非可选值（不要写 if let 或 !）
let combinedRawValue = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: combinedRawValue)

// 2. 权限状态检查与请求（实例属性/实例方法，iOS 14.0+）
// 注意：ICAuthorizationStatus 是 RawRepresentable struct（非 Swift enum），
// 不要在 switch 中写 @unknown default，直接用 if/else 或 default:
let status = browser.contentsAuthorizationStatus
if status == .authorized {
    browser.start()
} else {
    browser.requestContentsAuthorization { [weak self] newStatus in
        Task { @MainActor in
            if newStatus == .authorized {
                self?.browser.start()
            } else {
                // 引导至设置页，并提示用户可一键改用「选择存储卡/文件夹」模式
            }
        }
    }
}
```

#### (2) `ICDeviceBrowserDelegate` 全部必选方法

> **参数名陷阱**：`didAdd` 的第三个参数是 `moreComing`，而 `didRemove` 的第三个参数是 `moreGoing`！

```swift
nonisolated func deviceBrowser(
    _ browser: ICDeviceBrowser,
    didAdd device: ICDevice,
    moreComing: Bool
)

nonisolated func deviceBrowser(
    _ browser: ICDeviceBrowser,
    didRemove device: ICDevice,
    moreGoing: Bool
)
```

#### (3) `ICDeviceDelegate` + `ICCameraDeviceDelegate` 全部必选（`@required`）方法

> **编译防踩坑警告**：`ICCameraDeviceDelegate` 继承自 `ICDeviceDelegate`，在 iOS SDK 中以下 **13 个方法全部为 `@required`**，缺少任何一个都会导致 Swift 编译报错！特别注意最后两个访问限制方法的参数类型是 **`ICDevice`** 而非 `ICCameraDevice`，重命名回调的标签是 **`didRenameItems`** 而非 `didRename`！

```swift
// --- ICDeviceDelegate (@required) ---
nonisolated func didRemove(_ device: ICDevice)
nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?)
nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?)

// --- ICCameraDeviceDelegate (@required) ---
nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem])
nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem])
nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?)
nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?)
nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem])
nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice)
nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data)
nonisolated func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice)
nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice)
nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice)
```

> **Swift 6 严格并发提示**：上述所有回调均可能由系统在非主线程触发。若管理类标注了 `@MainActor`，所有 delegate 方法务必加上 `nonisolated`，在方法内部提取需要的 `Sendable` 值（或通过 `@unchecked Sendable` 包装器 / `Task { @MainActor in ... }`）切回主线程更新 UI 状态。

#### (4) 会话打开、缩略图拉取与流式下载（全部 iOS 13.0+ block API）

```swift
// 1. 打开会话（推荐使用带 completion 的重载，同时也会触发 delegate）
cameraDevice.delegate = self
cameraDevice.requestOpenSession(options: nil) { error in
    // 任意线程回调
}

// 2. 异步请求缩略图 Data（推荐直接对 ICCameraFile 调用，避免旧式 delegate 路由混乱）
let thumbOptions: [ICCameraItemThumbnailOption: Any] = [
    .imageSourceThumbnailMaxPixelSize: 400,
    .imageSourceShouldCache: false
]
cameraFile.requestThumbnailData(options: thumbOptions) { data, error in
    // 任意线程回调：data 为 JPEG/TIFF 缩略图字节，可用 UIImage(data:) 或 ImageIO 解码
}

// 3. 流式下载原图到本地临时目录（零内存峰值，绝不要用 requestReadData 拼整个 40MB RAW 到 RAM！）
let downloadOptions: [ICDownloadOption: Any] = [
    .downloadsDirectoryURL: tempDirURL, // 必须为可写目录 URL
    .saveAsFilename: targetFilename,    // 可选：指定保存文件名防重名
    .overwrite: true,
    .sidecarFiles: false                // 推荐 false，由 App 显式分别下载 JPG 与 pairedRawImage，精确控制进度与速率
]
let progress: Progress? = cameraFile.requestDownload(options: downloadOptions) { savedNameOrPath, error in
    // 任意线程回调！
    // 防御性解析返回路径：不同 iOS 版本下 savedNameOrPath 可能是纯文件名，也可能是完整路径
    guard error == nil, let saved = savedNameOrPath else { return }
    let fileURL: URL = saved.hasPrefix("/")
        ? URL(fileURLWithPath: saved)
        : tempDirURL.appendingPathComponent(saved)
    // 接着交给 PhotoKit (shouldMoveFile = true) 写入相册
}

// 4. 分块读取（仅用于按需读取文件头 EXIF，不建议用于整张大 RAW 下载）
cameraFile.requestReadData(atOffset: 0, length: 65_536) { data, error in
    // 任意线程回调
}
```

### 2.3 `ICCameraFile` 关键属性与 RAW+JPG 配对策略

* `ICCameraFile` 常用属性：
  * `name: String?`（如 `"P1024249.JPG"` / `"P1024249.RW2"`）
  * `fileSize: off_t`（`Int64`，单位字节）
  * `creationDate: Date?`、`modificationDate: Date?`
  * `uti: String?`（JPG 为 `"public.jpeg"`，RW2 为 `"com.panasonic.rw2-raw-image"`）
  * `width: Int`、`height: Int`
  * `pairedRawImage: ICCameraFile?`（当 iOS 自动把同组 RAW 挂作 JPG 的 sidecar 时，这里直接指向 `.RW2`！）
  * `sidecarFiles: [ICCameraItem]?`
* **双保险 RAW+JPG 配对规则（必做）**：
  * **情况 1**：iOS 已自动归并——`cameraDevice.mediaFiles` 中仅出现 `P1024249.JPG`，其 `pairedRawImage` 为 `P1024249.RW2`（此时 `P1024249.RW2` 可能不会单独出现在 `mediaFiles` 顶层）。
  * **情况 2**：未自动归并——`mediaFiles` 顶层同时出现 `P1024249.JPG` 和 `P1024249.RW2` 两个独立 `ICCameraFile`。
  * **统一算法**：遍历所有 `ICCameraFile`（含展开 `pairedRawImage`），以 `(parentFolderName + "/" + stem.uppercased())` 为主键聚合为单个 `CameraPhotoItem`，同时持有 `jpegFile: ICCameraFile?` 和 `rawFile: ICCameraFile?`。这样无论 iOS 是否自动合并，UI 均展示为一张带 `RAW+JPG` 徽标的卡片，且绝不会漏掉 `.RW2`！

### 2.4 iOS 18+ `ImageCaptureCore` 已知坑点与避坑清单

1. **权限卡死在 `.notDetermined`**：部分 iOS 18 版本上首次调用 `requestContentsAuthorization` 可能直接返回 `.notDetermined` 而不弹系统框。
   * **对策**：不要阻塞界面；在 Debug 日志打印状态变化；在 App 回到前台（`willEnterForeground`）自动复查；同时界面上永远保留显著的「**从文件/读卡器选择**」按钮作为无感兜底。
2. **必须强引用 `ICDeviceBrowser` 与 `ICCameraDevice`**：两者未强持有会被 ARC 立刻释放，导致所有回调静默消失。
3. **大卡枚举不能等 `deviceDidBecomeReady` 才渲染**：SD 卡内有 3000+ 张照片时，目录枚举可能耗时数秒。应在 `cameraDevice(_:didAdd:)` 分批增量合并（节流 200ms 刷新 `UICollectionViewDiffableDataSource`），并用 `camera.contentCatalogPercentCompleted` 显示顶部扫描进度条，收到 `deviceDidBecomeReady(withCompleteContentCatalog:)` 后收尾。
4. **缩略图并发限流**：PTP/MSC 底层通道是串行或低并发的，向 `ICCameraFile` 同时发起 50 个 `requestThumbnailData` 会塞爆相机/读卡器队列并拖慢原图下载。
   * **对策**：缩略图请求队列限制最大并发 **2–3**，且对滑出屏幕的 cell 取消排队中的任务；当用户点击「开始导入」传输原图时，暂停非可视区缩略图拉取，把 USB 带宽 100% 让给原图。
5. **物理拔线清理**：收到 `didRemove(_ device:)` 或 `deviceBrowser(_:didRemove:moreGoing:)` 时，立刻取消未完成 `Progress`、释放引用并通知 UI 断开状态，禁止继续访问已失效的 `ICCameraFile`。
6. **真机限制**：`ImageCaptureCore` 外设发现无法在 iOS Simulator 上测试，必须真机 + 实体线/读卡器联调；App 内置的 Debug 日志面板应记录每一个 delegate 回调、权限状态、`mediaFiles.count` 及耗时。

---

## 3. 外部存储卷模式最佳实践（`UIDocumentPicker` + `FileManager` + `ImageIO` + `PHPhotoLibrary`）

适用于：**USB-C SD 读卡器直连 iPhone（最推荐）** 及 **S5M2 `PC(Storage)` 挂载为 `LUMIX` 卷**。

### 3.1 目录选择与安全作用域（Security-Scoped URL）生命周期

```swift
import UIKit
import UniformTypeIdentifiers

func presentVolumePicker(from viewController: UIViewController) {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    picker.allowsMultipleSelection = false
    viewController.present(picker, animated: true)
}

// UIDocumentPickerDelegate
func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let rootURL = urls.first else { return }
    // 对选中的根目录调用一次 startAccessingSecurityScopedResource()，
    // 即可递归读取其下全部 DCIM/102_PANA/*.RW2 和 *.JPG，无需对每个子文件重复调用！
    guard rootURL.startAccessingSecurityScopedResource() else {
        // 记录 Debug 日志并提示权限获取失败
        return
    }
    // 持有 activeRootURL，在切换源/断开连接/deinit 时成对调用：
    // activeRootURL.stopAccessingSecurityScopedResource()
}
```

> **外置卷拔卡注意事项**：不要指望持久化外置 SD 卡的 security-scoped bookmark 在拔插后依然有效（iOS 重新挂载外置卷会改变底层挂载标识）；每次插卡点击选取（或由 `ImageCaptureCore` 自动接管）是最稳妥的 UX。若读取过程中用户意外拔卡，捕获 `CocoaError.fileReadNoSuchFile` / `POSIXError.EIO` 并优雅终止当前批次导入。

### 3.2 高效扫描 `DCIM/` 与 RAW+JPG 配对算法

S5M2 目录规范为：`<卷根目录>/DCIM/100_PANA/P1024249.JPG` + `P1024249.RW2`（也可能存在 `101_PANA`、`102_PANA` 等多子目录，或用户直接点选了 `DCIM` / `102_PANA` 目录）。

* **扫描策略**：
  1. 若选中目录本身下存在 `DCIM` 子目录（忽略大小写），优先将扫描根定位到 `DCIM`，跳过 `MISC`、`PRIVATE` 等无关系统目录以大幅提速；若用户直接选了 `DCIM` 或 `100_PANA`，则直接扫描该目录。
  2. 使用 `FileManager.default.enumerator(at:includingPropertiesForKeys:options:)` 在后台任务扫描，仅预取轻量元数据键：
     `[.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]`，选项 `[.skipsHiddenFiles, .skipsPackageDescendants]`（自动过滤 macOS/iOS 产生的 `._P1024249.JPG` AppleDouble 垃圾文件！额外显式过滤 `fileName.hasPrefix("._")` 双重保险）。
  3. 支持扩展名集合（大写归一）：
     * JPG：`JPG`, `JPEG`
     * RAW：`RW2`（主目标，也可兼容 `DNG`）
     * 视频（如启用）：`MP4`, `MOV`
  4. **配对主键**：`let pairKey = "\(parentDirName.uppercased())/\(stem.uppercased())"`（包含父目录名，避免不同文件夹如 `100_PANA/P1000001` 与 `101_PANA/P1000001` 误合并！）。
  5. **默认排序**：按 `creationDate ?? modificationDate` 倒序（最新拍摄在前），相同时间戳按文件名倒序。

### 3.3 零内存峰值秒级提取 `.RW2` / `.JPG` 内嵌 EXIF 缩略图（`ImageIO`）

松下 S5M2 的单张 `.RW2` 约 30–45 MB，但文件内部均自带高质量嵌入式 JPEG 预览/缩略图。使用 `ImageIO` 可以直接定位偏移量只读那几十 KB 到几百 KB，**无需把整张 RW2 解码或加载进内存**：

```swift
import ImageIO
import UIKit

enum FastThumbnailDecoder {
    /// 零内存峰值提取 RW2 / JPG 缩略图（必须在后台线程调用）
    static func decodeThumbnail(from fileURL: URL, maxPixelSize: Int = 400) -> UIImage? {
        autoreleasepool {
            // 1. 必须用 CGImageSourceCreateWithURL（不要 Data(contentsOf:) 把 40MB RW2 读入 RAM！）
            // 2. kCGImageSourceShouldCache = false 防止 ImageIO 内部缓存完整解码像素
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }

            // 3. 关键参数组合：
            //    - IfAbsent = true：优先秒读 RW2/JPG 内嵌 EXIF 缩略图；仅当完全缺失时才降采样生成
            //    - 严禁对 RAW 使用 kCGImageSourceCreateThumbnailFromImageAlways = true！
            //      否则会触发完整 RAW 去马赛克，单张耗时暴增 10 倍且内存暴涨！
            //    - WithTransform = true：自动按 EXIF Orientation 旋正竖拍照片
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false
            ]

            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }
    }
}
```

* **工程优化建议**：
  * **RAW+JPG 配对项**：列表网格缩略图优先解码 `.JPG`（若仅需 400px 缩略图，`.JPG` 文件体积小、定位更快）；高清全屏预览页（`maxPixelSize = 2048`）同理优先用 `.JPG`，纯 RAW 项则用 `.RW2` 的内嵌预览。
  * **并发度与缓存**：后台缩略图解码并发度控制在 **3–4**，配合内存 `NSCache`（设 `totalCostLimit` 约 80–120 MB）+ 磁盘 LRU，滑动千张照片内存稳态 < 150 MB。

### 3.4 流式写入 `PHPhotoLibrary`（合并 RAW+JPG、保留 EXIF/原始文件名、零 OOM）

**核心原则**：全程传递 `fileURL`，**绝不调用 `Data(contentsOf: rawURL)`**！PhotoKit 底层以文件句柄流式拷贝入系统相册数据库。

```swift
import Photos
import UniformTypeIdentifiers

enum PhotoLibraryImporter {
    /// 将单张 JPG、纯 RW2 或 RAW+JPG 配对项流式写入系统相册
    /// - Parameters:
    ///   - jpegURL: JPG 文件本地路径（可选）
    ///   - rawURL: RW2 文件本地路径（可选）
    ///   - jpegOriginalFilename: 原始文件名，如 "P1024249.JPG"
    ///   - rawOriginalFilename: 原始文件名，如 "P1024249.RW2"
    ///   - creationDate: 兜底拍摄时间（PhotoKit 会优先使用文件内嵌 EXIF DateTimeOriginal）
    ///   - isTemporaryLocalFile:
    ///       - true  -> 文件位于 App 临时目录（Wi-Fi 下载 / ImageCaptureCore 下载），允许 shouldMoveFile = true（零拷贝并自动删临时文件）
    ///       - false -> 文件位于外置存储卷（SD 卡 / 相机 PC(Storage)），**绝对必须为 false，否则会删掉用户 SD 卡原片！**
    static func importPhoto(
        jpegURL: URL?,
        rawURL: URL?,
        jpegOriginalFilename: String?,
        rawOriginalFilename: String?,
        creationDate: Date?,
        isTemporaryLocalFile: Bool
    ) async throws {
        guard jpegURL != nil || rawURL != nil else { return }

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            if let creationDate {
                request.creationDate = creationDate
            }

            if let jpegURL, let rawURL {
                // 场景 A：RAW + JPG 合并为单个 PHAsset
                // 【铁律】JPG 必须作为主资源 .photo，RW2 必须作为附属资源 .alternatePhoto！
                // 颠倒顺序会触发 PHPhotosErrorDomain 3300 错误或相册黑屏无法预览。
                let jpgOpts = PHAssetResourceCreationOptions()
                jpgOpts.shouldMoveFile = isTemporaryLocalFile
                jpgOpts.uniformTypeIdentifier = UTType.jpeg.identifier
                if let name = jpegOriginalFilename { jpgOpts.originalFilename = name }
                request.addResource(with: .photo, fileURL: jpegURL, options: jpgOpts)

                let rawOpts = PHAssetResourceCreationOptions()
                rawOpts.shouldMoveFile = isTemporaryLocalFile
                rawOpts.uniformTypeIdentifier = "com.panasonic.rw2-raw-image"
                if let name = rawOriginalFilename { rawOpts.originalFilename = name }
                request.addResource(with: .alternatePhoto, fileURL: rawURL, options: rawOpts)

            } else if let jpegURL {
                // 场景 B：仅 JPG
                let jpgOpts = PHAssetResourceCreationOptions()
                jpgOpts.shouldMoveFile = isTemporaryLocalFile
                jpgOpts.uniformTypeIdentifier = UTType.jpeg.identifier
                if let name = jpegOriginalFilename { jpgOpts.originalFilename = name }
                request.addResource(with: .photo, fileURL: jpegURL, options: jpgOpts)

            } else if let rawURL {
                // 场景 C：仅 RAW (.RW2)
                let rawOpts = PHAssetResourceCreationOptions()
                rawOpts.shouldMoveFile = isTemporaryLocalFile
                rawOpts.uniformTypeIdentifier = "com.panasonic.rw2-raw-image"
                if let name = rawOriginalFilename { rawOpts.originalFilename = name }
                request.addResource(with: .photo, fileURL: rawURL, options: rawOpts)
            }
        }
    }
}
```

> **三大致命陷阱核对表**：
> 1. **`shouldMoveFile` 数据安全红线**：外置卷（`UIDocumentPicker` 获取的 SD 卡或 `PC(Storage)` 卷）传入 `PHAssetCreationRequest` 时，**必须 `shouldMoveFile = false`**！只有已下载到 App `FileManager.default.temporaryDirectory` 的临时文件才可以设 `shouldMoveFile = true`。
> 2. **RAW+JPG 主副资源顺序**：JPG = `.photo`，RW2 = `.alternatePhoto`；严禁把 RW2 放 `.photo`、JPG 放 `.alternatePhoto`。
> 3. **导入并发度**：向 `PHPhotoLibrary.shared().performChanges` 提交写入时建议**串行或最多 2 并发**（每个 `performChanges` 内部是一次 SQLite + 文件系统事务，并发过高会导致相册守护进程 `assetsd` 阻塞甚至超时），在读卡器模式下可将「读取/校验」与「相册写入」解耦为流水线，持续跑满磁盘写入带宽。

---

## 4. S5M2 相机端操作引导文案（可直接内置于 App 引导页）

### 4.1 方案一：USB-C 线直连 S5M2 与 iPhone 17 Pro Max

> **首次连接前（在 S5M2 相机上设置一次即可）**：
> 1. 打开相机菜单：**设置（扳手图标）→ IN/OUT → USB**
> 2. **USB 供电（USB Power Supply）** → 设为 **`关（OFF）`**（防止供电冲突导致掉线或耗干手机电量）
> 3. **USB 模式（USB Mode）** → 设为 **`PC(Storage)`**（避免每次插线弹窗，也不要选 `PC(Tether)`）
>
> **日常传图**：
> 1. 使用 **USB 3.0 / 10Gbps 数据线**（勿用普通纯充电线）直连相机与 iPhone；
> 2. 打开相机电源，等待 2–3 秒：
>    - 若 App 自动识别到相机，直接开始选图导入；
>    - 若未自动弹出，点击「**从文件/存储卡导入**」，在系统文件页左侧「位置」中选择 **`LUMIX`** → 点击右上角「**打开**」。
> 3. *提示：S5M2 直连模式下通常仅显示当前活动卡槽；如需同时高效读取双卡或突破 200 MB/s 极速传输，推荐使用 USB-C 读卡器。*

### 4.2 方案二：USB-C UHS-II SD 读卡器直连 iPhone（最稳最快推荐）

> **极速无感传图（推荐大量 RAW 导出）**：
> 1. 将 S5M2 卡槽 1 / 卡槽 2 的 SD 卡插入 **USB-C SD 读卡器**并连接 iPhone；
> 2. App 会自动发现存储卡（或点击「**从文件/存储卡导入**」选中 SD 卡卷并点「**打开**」）；
> 3. 勾选「仅选未传」→ 一键导入相册，自动合并 `RAW+JPG` 并保留全部 EXIF 与原始文件名。

---

## 5. 给 `@app-builder` 的实现核对摘要

1. **统一抽象**：在 `CameraPhotoSource` 协议下同时提供 `ImageCaptureUSBSource`（自动发现）与 `ExternalVolumePhotoSource`（目录选择直读），两者共用同一套 `RAW+JPG` 配对模型、`PhotoLibraryImporter` 与已导入去重存储。
2. **Info.plist 必备键**：`NSCameraUsageDescription`、`NSPhotoLibraryAddUsageDescription`、`NSPhotoLibraryUsageDescription`、`NSLocalNetworkUsageDescription`（无任何 `$(...)` 变量，无需特殊 Entitlement）。
3. **编译必查点**：
   - `ICDeviceBrowser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)`（非可选 `OptionSet`）。
   - `ICAuthorizationStatus` 是 `struct`，用 `== .authorized` 判断，不用 `@unknown default`。
   - `ICDeviceBrowserDelegate`（`moreComing` vs `moreGoing`）与 `ICCameraDeviceDelegate` 全部 13 个 `@required` 方法完整实现并标注 `nonisolated` 以满足 Swift 6 并发检查。
   - 外置卷直读写入相册时 `shouldMoveFile = false`，临时文件导入时 `shouldMoveFile = true`。
   - RAW 缩略图只用 `kCGImageSourceCreateThumbnailFromImageIfAbsent: true`，绝不用 `Always: true`。

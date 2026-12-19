# Windows WSL2 + `xtool` 本地编译与 iPhone 17 Pro Max 真机调试手册

本手册用于在 **Windows 11（无 Mac）** 环境下，通过 **WSL2 (Ubuntu 24.04) + Swift 6.4 + `xtool` + `usbipd-win`** 本地编译原生 Swift/UIKit iOS 应用（`LumixFast`），并通过 USB-C 直接签名安装到 **iPhone 17 Pro Max**。

---

## 1. 本机环境基线与工具链版本

已实测确认本机状态与目标工具版本：

| 项目 | 本机状态 / 目标版本 | 说明 |
| :--- | :--- | :--- |
| 操作系统 | Windows 11 Build 26300 (`AMD64` / `x86_64`) | 支持 WSL2 与 `usbipd-win` x64 |
| WSL2 | WSL `3.0.5.0`，内核 `6.18.58.1-1`，默认版本 `2` | WSL2 底座已就绪 |
| WSL2 发行版 | **`Ubuntu-24.04` (Ubuntu 24.04.5 LTS) 已自动安装并设为默认** | 已预配置 `/etc/wsl.conf` (`systemd=true`)，首次启动按提示创建 Linux 用户即可 |
| Linux Swift | **✅ 已安装 `Swift 6.4.4 (swift-6.4.4-RELEASE)`** | 系统级安装在 `/opt/swift/6.4.4`（所有用户全局可用） |
| `xtool` | **✅ 已安装增强版 `xtool 1.25.1`（含 Mac Anisette 多节点容灾 + `XTL_ANISETTE_URL` + Apple GSA 503 重试）** | 基于官方 `v1.25.1` + 审查后的上游 PR #535 本地编译于 `/opt/xtool-patched/bin/xtool` → `/usr/local/bin/xtool`（原版保留在 `/opt/xtool`）；已实测 `xtool ds anisette` 成功签发 Mac Anisette 头 |
| USB 通信工具 | **✅ 已安装 `usbmuxd 1.1.1`、`idevice_id`、`ideviceinfo`、`rsync`** | 位于 `/usr/sbin/usbmuxd`、`/usr/bin/idevice_id` |
| 磁盘空间 | `C:` ~97.5 GB 可用，`E:` ~164.5 GB 可用 | 建议为 `Xcode.xip` 解压预留 25–30 GB |
| Apple USB 服务 | `Apple Mobile Device Service` 运行中（`127.0.0.1:27015`） | Windows 侧已自带 iPhone 驱动，备选方案 B 可直接端口转发 |
| `usbipd-win` | ⏳ 待用户管理员权限安装（`winget` 可用，最新 `v5.3.0`） | 需 UAC 提权，运行 `.\scripts\windows-setup-usbipd.ps1` |
| Xcode SDK | **✅ 已安装 `Darwin Swift SDK` (`iPhoneOS27.3.sdk`)** | 提取自 `Xcode_27.3.xip`，位于 `/home/zou/.swiftpm/swift-sdks/darwin.artifactbundle`；已实测本地 24 秒编出 `arm64` `LumixFast.app` |
| Apple ID 登录 | ⏳ 待用户交互执行 `xtool auth login` | 仅剩登录 Apple ID + 2FA 即可本地签名安装到 iPhone 17 Pro Max |

### 配套辅助脚本（位于 `scripts/`）

- `scripts/windows-setup-usbipd.ps1`：Windows 管理员侧一键安装 `usbipd-win`、检查 Ubuntu 24.04，并支持 `-RelayMode` 配置方案 B 端口转发。
- `scripts/windows-attach-iphone.ps1`：日常一键将 USB-C 连接的 iPhone 17 Pro Max 透传到 WSL2（自动识别 Apple VID `05ac` 的 `BUSID`）。
- `scripts/wsl-install-xtool.sh`：WSL2 Ubuntu 内一键安装 `usbmuxd` / `libimobiledevice` / Swift 6.4（`swiftly`）以及 **FUSE-free 解压版 `xtool`**。
- `scripts/wsl-dev.sh`：日常一键同步源码到 Linux ext4 高速构建目录并执行 `xtool dev` 真机编译安装。

---

## 2. 一次性环境配置（按顺序执行）

### 步骤 1（Windows 管理员终端）：安装 `usbipd-win` 与确认 Ubuntu 24.04

> 需要管理员 UAC 权限（因为 `usbipd-win` 会安装 USB/IP 系统驱动与服务）。

以 **管理员身份** 打开 PowerShell，进入工作区执行：

```powershell
cd E:\code-workspace\Lumix-App
.\scripts\windows-setup-usbipd.ps1
```

也可以手动分步执行：

```powershell
# 1. 安装 usbipd-win（安装完成后需重开终端使 usbipd 进入 PATH）
winget install --interactive --exact dorssel.usbipd-win

# 2. 若尚未安装 Ubuntu-24.04，执行：
wsl --install -d Ubuntu-24.04 --web-download
```

首次启动 `Ubuntu-24.04`（在普通终端运行 `wsl -d Ubuntu-24.04`）时，按提示设置一个 Linux 用户名和密码（例如 `dev`）。

---

### 步骤 2（WSL2 Ubuntu 内）：一键安装依赖、Swift 6.4 与 `xtool`

在 WSL2 Ubuntu 终端内运行：

```bash
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-install-xtool.sh
```

脚本会自动完成以下全部工作：
1. 安装 Ubuntu 基础依赖、`usbmuxd`、`libimobiledevice-utils`、`usbutils`、`rsync`、`libfuse2t64` 等；
2. 通过官方工具链管理器 **`swiftly`** 安装 **Swift 6.4** 并写入 `~/.bashrc`；
3. 下载最新版 `xtool-x86_64.AppImage`，通过 **`--appimage-extract` 解压至 `/opt/xtool` 并软链至 `/usr/local/bin/xtool`**（彻底避免 WSL2 下 AppImage FUSE 死锁问题）；
4. 在 `/etc/wsl.conf` 中写入 `systemd=true` 以便 `usbmuxd` 作为服务运行。

完成后，在 **Windows PowerShell** 执行一次重启让 `systemd` 生效：

```powershell
wsl --shutdown
```

然后重新打开 WSL2 验证：

```bash
swift --version      # 应显示 Swift version 6.4.x
xtool --help         # 应显示 OVERVIEW: Cross-platform Xcode replacement
```

---

### 步骤 3（人工浏览器下载）：下载 `Xcode.xip` 并复制到 Linux 原生分区

1. 在 Windows 浏览器打开 Apple 开发者下载页并登录 Apple ID：  
   **<https://developer.apple.com/download/all/?q=Xcode>**
2. 下载 **Xcode 27.1**（或当前最新正式版）的 `.xip` 压缩包（由于需要 Apple ID 登录鉴权，不能用 `curl` 直接下载）。
3. **关键优化**：把下载好的 `.xip` 从 Windows 盘复制到 WSL2 的 Linux ext4 目录（切勿直接从 `/mnt/c/...` 原地解压，WSL2 9P 跨文件系统 I/O 会导致解压极慢甚至卡死）：

```bash
mkdir -p ~/Downloads
cp /mnt/c/Users/<你的Windows用户名>/Downloads/Xcode_*.xip ~/Downloads/
ls -lh ~/Downloads/Xcode_*.xip
```

---

### 步骤 4（一次性交互）：执行 `xtool setup` 绑定 Apple ID 与 iOS SDK

在 WSL2 Ubuntu 中运行：

```bash
xtool setup
```

按终端提示依次操作：

1. **选择登录方式 (`Select login mode`)**：
   - 免费 Apple ID（无 $99/年付费开发者计划）：选 **`1`（Password）**。输入 Apple ID 邮箱、密码，并在 iPhone/受信任设备上确认 **6 位双重认证（2FA）验证码**。
     > 提示：密码登录走 Apple 私有认证接口，凭据仅直连 Apple 服务器；如追求更稳妥，可使用专用备用 Apple ID。
   - 付费 Apple Developer Program 账号：推荐选 **`0`（API Key）**（在 App Store Connect 创建 `App Manager` 权限的 Team Key）。
2. **输入 `Xcode.xip` 路径 (`Path to Xcode.xip`)**：
   输入刚才复制好的 Linux 路径，例如：
   ```text
   /home/<你的Linux用户名>/Downloads/Xcode_27.1.xip
   ```
3. 等待 `xtool` 自动解压 `Xcode.xip` 并构建精简版 Darwin / iOS Swift SDK。
4. 验证 SDK 注册成功：

```bash
swift sdk list
# 输出应包含：darwin
```

> 释放磁盘空间：确认 `swift sdk list` 已有 `darwin` 后，可删除 `~/Downloads/Xcode_*.xip`（以及 Windows 下的原压缩包）释放约 15–20 GB 空间。

---

### 步骤 5（iPhone 17 Pro Max 首次真机准备）

1. 使用 **支持数据传输的 USB-C 线** 将 iPhone 17 Pro Max 接入电脑（建议使用主板原生 USB-C/USB 3 口，避免仅供电线）。
2. 解锁 iPhone，弹出 **「要信任此电脑吗？」** 时点击 **信任** 并输入锁屏密码。
3. 首次装机如提示未开启开发者模式：在 iPhone 上进入 **设置 → 隐私与安全性 → 开发者模式**，打开并按提示重启手机。
4. 首次安装 `LumixFast` 后打开如提示「不受信任的开发者」：在 iPhone 上进入 **设置 → 通用 → VPN 与设备管理**，点击你的 Apple ID 证书并选择 **信任**。

---

## 3. 日常 `xtool dev` 真机编译与调试流程

完成一次性配置后，日常改代码 → 编译 → 安装到 iPhone 17 Pro Max 只需两步：

### 第一步：Windows 侧把 iPhone 透传给 WSL2

> 仅第一次给某台 iPhone 执行 `usbipd bind` 时需要管理员 PowerShell；绑定过一次后，以后每次插拔只需普通 PowerShell 执行 `attach`！

```powershell
# 在 E:\code-workspace\Lumix-App 目录下执行（自动找 Apple iPhone 的 BUSID 并 attach）
.\scripts\windows-attach-iphone.ps1
```

常用参数：

```powershell
.\scripts\windows-attach-iphone.ps1 -List        # 查看所有 USB 设备和 BUSID
.\scripts\windows-attach-iphone.ps1 -BusId 1-5   # 手动指定 BUSID
.\scripts\windows-attach-iphone.ps1 -AutoAttach  # 拔插自动重连（保持窗口开启）
.\scripts\windows-attach-iphone.ps1 -Detach      # 释放 iPhone 回 Windows（例如要用 Windows 传文件时）
```

### 第二步：WSL2 侧编译并安装到 iPhone

在 WSL2 Ubuntu 终端执行：

```bash
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh
```

脚本默认会把 `/mnt/e/code-workspace/Lumix-App` 增量 `rsync` 到 Linux 原生分区 `~/lumix-build`（保留 `.build` 增量缓存），再执行 `xtool dev`，增量编译速度比直接在 `/mnt/e` 上快 5–10 倍。

常用命令变体：

```bash
# 仅编译打包，生成 ~/lumix-build/xtool/LumixFast.app（不连接手机）
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh build

# Release 优化模式编译装机（正式测速推荐！）
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --release

# 走方案 B（Windows Apple Mobile Device Service 27015 端口转发，不走 usbipd）
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --relay

# 直接在 /mnt/e 原地编译（不 rsync）
bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --in-place

# 查看已连接的 iOS 设备
xtool devices
```

---

## 4. `LumixFast` 的 `xtool` 工程结构说明

为了同时兼容 **本地 `xtool`（Linux/WSL2）** 与 **云端 XcodeGen / GitHub Actions（macOS）**，本仓库遵循 `xtool` v1.25.1 实测规范：

- **`Package.swift`**：
  - 使用 `// swift-tools-version: 6.0`，`platforms: [.iOS(.v17)]`；
  - 暴露唯一的默认自动库产物 `.library(name: "LumixFast", targets: ["LumixFast"])` 与 `.target(name: "LumixFast", ...)`（**不要**改为 `.executableTarget`，`xtool` 内部 `Packer` 会自动生成可执行包装目标并链接 `@main AppDelegate`）；
  - 系统框架（`UIKit`、`Photos`、`ImageCaptureCore`、`ImageIO`、`UniformTypeIdentifiers`、`Network`）通过 Swift `import` 自动 autolink。
- **`xtool.yml`**：
  - 声明 `version: 1`、`bundleID`、`product: LumixFast`、`infoPath: Resources/Info.plist`；
  - 不配置受限的 `entitlementsPath`（确保免费 Apple ID 零报错侧载）。
- **`Resources/Info.plist`**：
  - 仅放自定义键（权限文案、`UIApplicationSceneManifest`、ATS、显示名称等），**不含 `$(PRODUCT_MODULE_NAME)` 等 Xcode 宏变量**（`xtool` 不做宏替换，直接合并字典）。

---

## 5. 常见问题与排错指南（WSL2 + iPhone 17 Pro Max）

### 问题 A：`Error: AFCClient.Error.muxError`（`usbipd` 装机传输报错）

这是 WSL2 + `usbipd-win` 传输大包到 iOS 设备时的经典已知问题（`xtool` Issue #19）。本机已确认 **`Apple Mobile Device Service` 正在运行并监听 `127.0.0.1:27015`**，可以直接无缝切换至 **方案 B（端口转发直连 Windows usbmuxd，无需 `usbipd`）**：

1. 先确保 iPhone **没有**被 `usbipd` 占用（若已 attach，先运行 `.\scripts\windows-attach-iphone.ps1 -Detach`），让 Windows 正常识别 iPhone。
2. 在 **管理员 PowerShell** 运行一次端口转发与防火墙放行：
   ```powershell
   .\scripts\windows-setup-usbipd.ps1 -RelayMode
   ```
   > 注意：每次 Windows 重启或 `wsl --shutdown` 后 WSL 网关 IP 可能变化，若转发失效重跑一次该命令即可。
3. 在 WSL2 中使用 `--relay` 运行：
   ```bash
   bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-dev.sh --relay
   ```
   或手动设置环境变量：
   ```bash
   export USBMUXD_SOCKET_ADDRESS="$(ip route list default | awk '{print $3}'):27015"
   idevice_id -l
   xtool dev
   ```

---

### 问题 B：`xtool setup` 卡在 `[Extracting XIP] 72%` 或报 `libfuse.so.2` 错误

- **原因**：在 WSL2 内直接运行未解压的 `xtool.AppImage` 会通过 FUSE 挂载，大文件解压时易触发内核 `fuse_dev_do_read` 死锁（`xtool` Issue #316），或者缺少 `libfuse2t64`。
- **解决**：
  1. 使用本仓库脚本 `scripts/wsl-install-xtool.sh` 安装（默认采用 `--appimage-extract` 解压运行，完全绕开 FUSE）；
  2. 确保 `Xcode.xip` 位于 Linux 原生分区 `~/Downloads/` 而非 `/mnt/c/`；
  3. 若此前卡死残留了进程，先 `pkill -f xtool || true` 再重新执行 `xtool setup`。

---

### 问题 C：`idevice_id -l` 无输出或 `usbipd attach` 失败

1. **检查 Windows 防火墙**：若网络配置为「公用网络」，防火墙可能拦截 `usbipd` 的 TCP `3240` 端口。可在管理员 PowerShell 放行或将虚拟网卡切为专用网络。
2. **检查 WSL2 内的 `usbmuxd`**：
   ```bash
   lsusb | grep -i apple        # 确认 USB 设备已透传到 Linux
   pgrep -a usbmuxd             # 确认 usbmuxd 正在运行
   sudo usbmuxd                 # 若未运行则手动拉起
   ideviceinfo -s               # 确认能读到 iPhone 信息
   ```
3. **检查 iPhone 锁屏状态**：连接时务必解锁 iPhone 并点过「信任此电脑」。

---

### 问题 D：免费 Apple ID 侧载限制说明

- **7 天有效期**：免费个人 Apple ID 签名的 App 有效期为 7 天；到期后直接重新运行一次 `wsl-dev.sh` 覆盖安装即可续签，**App 内设置与已导记录不会丢失**。
- **3 个 App 上限**：同一台 iPhone 上通过免费账号同时激活的侧载 App 最多 3 个。
- **`XTL-` 前缀**：`xtool` 免费签名时会自动将 Bundle ID 加上个人前缀（如 `XTL-xxxx.com.lumixfast.app`）以避免全球 App ID 冲突，属正常设计。

---

### 问题 E：`xtool auth login` 报 `GET https://mac-ani.jkcoxson.com/v3/client_info failed: HTTP 502` 或 `GsService2` 503

- **原因**：
  1. 官方已发布的 `xtool v1.25.1` AppImage 把默认 Anisette 服务器硬编码为 `https://mac-ani.jkcoxson.com`（无 CLI 参数或环境变量覆盖），当该节点宕机返回 `HTTP 502` 时无法登录。
  2. Apple Developer Services / GrandSlam 仅接受 **Mac Anisette v3** 节点（`<MacBookPro...> <Mac OS X;...>`），自建 Android/Windows ADI 版 `anisette-v3-server` 会被 Apple 以 `-29003` 环境不匹配拒绝。
- **本机已彻底修复**：
  - 本机 `/usr/local/bin/xtool` 已基于官方 `v1.25.1` + 逐行审查后的上游 PR #535 本地编译安装（`/opt/xtool-patched/bin/xtool`，原版备份在 `/opt/xtool`），具备：
    1. **多 Mac Anisette v3 节点自动故障转移**（优先顺序：`https://ani3.stikstore.app` → `https://new.ani.sidestore.io` → `https://ani.sidestore.io` → `https://ani.846969.xyz` → `https://mac-ani.jkcoxson.com`）；
    2. **支持 `XTL_ANISETTE_URL` 环境变量**固定指定单个 HTTPS Mac Anisette v3 服务器；
    3. **Apple `GsService2` 瞬时 `502/503/504` 自动退避重试** + `Content-Type: text/xml` 与 `<Mac OS X;` 客户端标识规范化。
- **日常验证与手动指定节点**：
  ```bash
  # 验证 Anisette 签发是否正常（无需登录）
  xtool ds anisette

  # 直接登录（自动优先走健康的 Mac Anisette 节点）
  xtool auth login

  # 如需手动固定某个 Mac Anisette v3 节点（例如 ani3.stikstore.app 或 new.ani.sidestore.io）：
  XTL_ANISETTE_URL=https://ani3.stikstore.app xtool auth login
  ```

---

### 问题 F：不想本地下载 `Xcode.xip` 时的云端备选方案

如果暂时不方便下载十几 GB 的 `Xcode.xip`，可以直接推送代码到 GitHub，通过本仓库的 `.github/workflows/build-ios.yml`（GitHub Actions macOS Runner）自动编译产出未签名 `.ipa`，在 Windows 上用 **Sideloadly** 或 **AltStore** 安装到 iPhone 17 Pro Max。

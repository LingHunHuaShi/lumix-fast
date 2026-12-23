import UIKit

/// Native iOS `.insetGrouped` **设置** tab hosting wireless preferences, import & cache preferences,
/// and the relocated full-screen **Debug 日志** entry.
@MainActor
public final class SettingsViewController: UITableViewController {
    private enum Section: Int, CaseIterable {
        case connection
        case storage
        case diagnostics
        case about

        var headerTitle: String? {
            switch self {
            case .connection: return "无线与连接"
            case .storage: return "导入与存储"
            case .diagnostics: return "诊断与调试"
            case .about: return "关于"
            }
        }

        var footerTitle: String? {
            switch self {
            case .connection:
                return "蓝牙自动开热点支持 S5M2 / S5M2X / S9 / G9II / GH7 / S1II 等 LUMIX Lab 机型；旧款机身可切回手动直连。"
            case .storage:
                return "更多偏好设置将随后续版本逐步扩展。"
            case .diagnostics:
                return "实时记录蓝牙、Wi-Fi 热点、HTTPS 鉴权与 USB 传输日志，方便排查连接问题。"
            case .about:
                return nil
            }
        }
    }

    private enum ConnectionRow: Int, CaseIterable {
        case wifiMode
        case pairedBluetoothCamera
        case manualCameraIP
        case connectionGuide
    }

    private enum StorageRow: Int, CaseIterable {
        case albumTarget
        case thumbnailCacheLimit
        case clearThumbnailCache
        case resetImportHistory
    }

    private enum DiagnosticsRow: Int, CaseIterable {
        case debugLog
    }

    private enum AboutRow: Int, CaseIterable {
        case version
    }

    private let hub: CameraSessionHub
    private var cachedDiskUsageBytes: Int64 = 0
    private var logCount: Int = 0

    private nonisolated(unsafe) var logObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var bleObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var modeObserver: (any NSObjectProtocol)?

    public init(hub: CameraSessionHub) {
        self.hub = hub
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let logObserver { NotificationCenter.default.removeObserver(logObserver) }
        if let bleObserver { NotificationCenter.default.removeObserver(bleObserver) }
        if let modeObserver { NotificationCenter.default.removeObserver(modeObserver) }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "设置"
        navigationItem.largeTitleDisplayMode = .always
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "SettingCell")
        logCount = DebugLogger.shared.allEntries().count

        observeUpdates()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        logCount = DebugLogger.shared.allEntries().count
        refreshDiskUsage()
        tableView.reloadData()
    }

    private func observeUpdates() {
        logObserver = NotificationCenter.default.addObserver(
            forName: DebugLogger.didAppendNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let latest = DebugLogger.shared.allEntries().count
                if latest != self.logCount {
                    self.logCount = latest
                    let ip = IndexPath(row: DiagnosticsRow.debugLog.rawValue, section: Section.diagnostics.rawValue)
                    if self.tableView.indexPathsForVisibleRows?.contains(ip) == true {
                        self.tableView.reloadRows(at: [ip], with: .none)
                    }
                }
            }
        }

        bleObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.bleWorkflowDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let ip = IndexPath(row: ConnectionRow.pairedBluetoothCamera.rawValue, section: Section.connection.rawValue)
                if self.tableView.indexPathsForVisibleRows?.contains(ip) == true {
                    self.tableView.reloadRows(at: [ip], with: .none)
                }
            }
        }

        modeObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.wifiModeDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tableView.reloadSections(IndexSet(integer: Section.connection.rawValue), with: .none)
            }
        }
    }

    private func refreshDiskUsage() {
        Task { [weak self] in
            let bytes = await ImageThumbnailCache.shared.currentDiskUsageBytes()
            guard let self else { return }
            self.cachedDiskUsageBytes = bytes
            let ip = IndexPath(row: StorageRow.thumbnailCacheLimit.rawValue, section: Section.storage.rawValue)
            if self.tableView.indexPathsForVisibleRows?.contains(ip) == true {
                self.tableView.reloadRows(at: [ip], with: .none)
            }
        }
    }

    // MARK: - UITableViewDataSource

    public override func numberOfSections(in tableView: UITableView) -> Int {
        Section.allCases.count
    }

    public override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let sec = Section(rawValue: section) else { return 0 }
        switch sec {
        case .connection: return ConnectionRow.allCases.count
        case .storage: return StorageRow.allCases.count
        case .diagnostics: return DiagnosticsRow.allCases.count
        case .about: return AboutRow.allCases.count
        }
    }

    public override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        Section(rawValue: section)?.headerTitle
    }

    public override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        Section(rawValue: section)?.footerTitle
    }

    public override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "SettingCell", for: indexPath)
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default

        guard let section = Section(rawValue: indexPath.section) else { return cell }

        switch section {
        case .connection:
            guard let row = ConnectionRow(rawValue: indexPath.row) else { return cell }
            switch row {
            case .wifiMode:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "wifi")
                cfg.imageProperties.tintColor = .systemBlue
                cfg.text = "Wi-Fi 连接方式"
                cell.contentConfiguration = cfg
                cell.selectionStyle = .none
                cell.accessoryView = makePopupAccessory(
                    title: hub.wifiMode.shortTitle,
                    menu: buildWiFiModeMenu()
                )
            case .pairedBluetoothCamera:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "dot.radiowaves.left.and.right")
                cfg.imageProperties.tintColor = .systemIndigo
                cfg.text = "蓝牙已配对相机"
                cfg.secondaryText = hub.labWiFiSource.bleManager.pairedCamera?.displayName ?? "未配对"
                cell.contentConfiguration = cfg
                cell.accessoryType = .disclosureIndicator
            case .manualCameraIP:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "network")
                cfg.imageProperties.tintColor = .systemTeal
                cfg.text = "手动模式相机 IP"
                cfg.secondaryText = hub.wifiSource.configuredHost
                cell.contentConfiguration = cfg
                cell.accessoryType = .disclosureIndicator
            case .connectionGuide:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "questionmark.circle")
                cfg.imageProperties.tintColor = .systemOrange
                cfg.text = "相机连接指南"
                cell.contentConfiguration = cfg
                cell.accessoryType = .disclosureIndicator
            }

        case .storage:
            guard let row = StorageRow(rawValue: indexPath.row) else { return cell }
            switch row {
            case .albumTarget:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "photo.on.rectangle.angled")
                cfg.imageProperties.tintColor = .systemBlue
                cfg.text = "导入目标相册"
                cell.contentConfiguration = cfg
                cell.selectionStyle = .none
                cell.accessoryView = makePopupAccessory(
                    title: shortAlbumTitle(PhotoLibraryImporter.shared.albumTarget),
                    menu: buildAlbumTargetMenu()
                )
            case .thumbnailCacheLimit:
                let capMB = ImageThumbnailCache.shared.diskLimitMB
                let usedText = ByteCountFormatter.string(fromByteCount: cachedDiskUsageBytes, countStyle: .file)
                var cfg = UIListContentConfiguration.subtitleCell()
                cfg.image = UIImage(systemName: "internaldrive")
                cfg.imageProperties.tintColor = .systemPurple
                cfg.text = "缩略图本地缓存"
                cfg.secondaryText = (capMB == 0) ? "已关闭（仅内存）" : "已用 \(usedText)"
                cfg.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = cfg
                cell.selectionStyle = .none
                cell.accessoryView = makePopupAccessory(
                    title: (capMB == 0) ? "关闭" : "\(capMB) MB",
                    menu: buildCacheLimitMenu()
                )
            case .clearThumbnailCache:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "trash")
                cfg.imageProperties.tintColor = .systemOrange
                cfg.text = "清空缩略图缓存"
                cell.contentConfiguration = cfg
            case .resetImportHistory:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "arrow.counterclockwise")
                cfg.imageProperties.tintColor = .systemRed
                cfg.text = "重置已导入记录"
                cfg.textProperties.color = .systemRed
                cell.contentConfiguration = cfg
            }

        case .diagnostics:
            var cfg = UIListContentConfiguration.valueCell()
            cfg.image = UIImage(systemName: "terminal")
            cfg.imageProperties.tintColor = .systemGreen
            cfg.text = "Debug 日志"
            cfg.secondaryText = "\(logCount) 条"
            cell.contentConfiguration = cfg
            cell.accessoryType = .disclosureIndicator

        case .about:
            var cfg = UIListContentConfiguration.valueCell()
            cfg.image = UIImage(systemName: "info.circle")
            cfg.imageProperties.tintColor = .secondaryLabel
            cfg.text = "版本"
            let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
            cfg.secondaryText = "\(ver) (\(build))"
            cell.contentConfiguration = cfg
            cell.selectionStyle = .none
        }

        return cell
    }

    // MARK: - UITableViewDelegate

    public override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let section = Section(rawValue: indexPath.section) else { return }

        switch section {
        case .connection:
            guard let row = ConnectionRow(rawValue: indexPath.row) else { return }
            switch row {
            case .wifiMode:
                break
            case .pairedBluetoothCamera:
                presentPairedCameraSheet(sourceIndexPath: indexPath)
            case .manualCameraIP:
                presentManualIPAlert()
            case .connectionGuide:
                presentConnectionGuideAlert()
            }

        case .storage:
            guard let row = StorageRow(rawValue: indexPath.row) else { return }
            switch row {
            case .albumTarget, .thumbnailCacheLimit:
                break
            case .clearThumbnailCache:
                ImageThumbnailCache.shared.clearAll()
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    self?.refreshDiskUsage()
                }
                showGlassToast("已清空全部缩略图缓存")
            case .resetImportHistory:
                presentResetImportHistoryAlert()
            }

        case .diagnostics:
            let debugVC = DebugLogViewController()
            navigationController?.pushViewController(debugVC, animated: true)

        case .about:
            break
        }
    }

    // MARK: - Native iOS Inline Pop-Up Menu Accessories

    private func makePopupAccessory(title: String, menu: UIMenu) -> UIButton {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .secondaryLabel
        cfg.indicator = .popup
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 2)
        var attr = AttributedString(title)
        attr.font = .systemFont(ofSize: 15, weight: .regular)
        cfg.attributedTitle = attr

        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.menu = menu
        btn.sizeToFit()
        return btn
    }

    private func buildWiFiModeMenu() -> UIMenu {
        let actions = WiFiConnectionMode.allCases.map { mode in
            UIAction(
                title: mode.displayTitle,
                state: (mode == hub.wifiMode) ? .on : .off
            ) { [weak self] _ in
                self?.hub.setWiFiMode(mode)
                self?.showGlassToast("Wi-Fi 连接方式已设为：\(mode.shortTitle)")
            }
        }
        return UIMenu(title: "Wi-Fi 连接方式", children: actions)
    }

    private func buildAlbumTargetMenu() -> UIMenu {
        let current = PhotoLibraryImporter.shared.albumTarget
        let actions = ImportAlbumTarget.allCases.map { target in
            UIAction(
                title: target.displayTitle,
                state: (target == current) ? .on : .off
            ) { [weak self] _ in
                PhotoLibraryImporter.shared.albumTarget = target
                self?.tableView.reloadRows(
                    at: [IndexPath(row: StorageRow.albumTarget.rawValue, section: Section.storage.rawValue)],
                    with: .none
                )
                self?.showGlassToast("导入目标相册：\(target.displayTitle)")
            }
        }
        return UIMenu(title: "导入目标相册", children: actions)
    }

    private func buildCacheLimitMenu() -> UIMenu {
        let currentCap = ImageThumbnailCache.shared.diskLimitMB
        var actions: [UIAction] = ImageThumbnailCache.presetDiskLimitsMB.map { mb in
            let label: String
            if mb == 0 {
                label = "关闭本地缓存（仅内存）"
            } else if mb == ImageThumbnailCache.defaultDiskLimitMB {
                label = "\(mb) MB（推荐）"
            } else {
                label = "\(mb) MB"
            }
            return UIAction(
                title: label,
                state: (currentCap == mb) ? .on : .off
            ) { [weak self] _ in
                ImageThumbnailCache.shared.setDiskLimitMB(mb)
                self?.tableView.reloadRows(
                    at: [IndexPath(row: StorageRow.thumbnailCacheLimit.rawValue, section: Section.storage.rawValue)],
                    with: .none
                )
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    self?.refreshDiskUsage()
                }
                self?.showGlassToast(mb == 0 ? "已关闭缩略图本地缓存" : "缓存上限已设为 \(mb) MB")
            }
        }
        let isCustom = !ImageThumbnailCache.presetDiskLimitsMB.contains(currentCap)
        actions.append(UIAction(
            title: isCustom ? "自定义容量（当前 \(currentCap) MB）..." : "自定义容量 (MB)...",
            image: UIImage(systemName: "slider.horizontal.3"),
            state: isCustom ? .on : .off
        ) { [weak self] _ in
            self?.presentCustomCacheLimitAlert()
        })
        return UIMenu(title: "缩略图本地缓存上限", children: actions)
    }

    private func shortAlbumTitle(_ target: ImportAlbumTarget) -> String {
        switch target {
        case .lumixFast: return "LumixFast"
        case .lumixLab: return "LUMIX Lab"
        case .systemOnly: return "仅系统相册"
        }
    }

    // MARK: - Alerts & Sheets

    private func presentPairedCameraSheet(sourceIndexPath: IndexPath) {
        let paired = hub.labWiFiSource.bleManager.pairedCamera
        let title = paired.map { "蓝牙相机：\($0.displayName)" } ?? "尚未配对蓝牙相机"
        var lines: [String] = []
        if let paired {
            if let fw = paired.firmwareVersion, !fw.isEmpty { lines.append("固件版本：v\(fw)") }
            if let ssid = paired.lastSSID, !ssid.isEmpty { lines.append("机内热点：\(ssid)") }
        } else {
            lines.append("请前往「传输 → Wi-Fi 无线连接」扫描并配对你的 Lumix 相机。")
        }

        let sheet = UIAlertController(title: title, message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        if paired != nil {
            sheet.addAction(UIAlertAction(title: "重新连接蓝牙", style: .default) { [weak self] _ in
                self?.hub.labWiFiSource.reconnectBLE()
                self?.showGlassToast("正在重新搜索已配对相机蓝牙...")
            })
            sheet.addAction(UIAlertAction(title: "解除蓝牙绑定", style: .destructive) { [weak self] _ in
                self?.hub.labWiFiSource.unpairCamera()
                self?.tableView.reloadRows(at: [sourceIndexPath], with: .none)
                self?.showGlassToast("已解除当前相机蓝牙绑定")
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: sourceIndexPath) {
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func presentManualIPAlert() {
        let alert = UIAlertController(
            title: "设置手动模式相机 IP",
            message: "Lumix 相机机内热点默认 IP 为 192.168.54.1；若通过路由器连接可填写局域网 IP。",
            preferredStyle: .alert
        )
        alert.addTextField { [weak self] tf in
            tf.text = self?.hub.wifiSource.configuredHost
            tf.placeholder = "192.168.54.1"
            tf.keyboardType = .decimalPad
        }
        alert.addAction(UIAlertAction(title: "恢复默认", style: .default) { [weak self] _ in
            self?.hub.wifiSource.configuredHost = LumixSSDPDiscovery.defaultHotspotIP
            self?.tableView.reloadRows(
                at: [IndexPath(row: ConnectionRow.manualCameraIP.rawValue, section: Section.connection.rawValue)],
                with: .none
            )
            self?.showGlassToast("已恢复默认 IP: 192.168.54.1")
        })
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.hub.wifiSource.configuredHost = text
            self?.tableView.reloadRows(
                at: [IndexPath(row: ConnectionRow.manualCameraIP.rawValue, section: Section.connection.rawValue)],
                with: .none
            )
            self?.showGlassToast("已保存相机 IP: \(self?.hub.wifiSource.configuredHost ?? "")")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentCustomCacheLimitAlert() {
        let currentMB = ImageThumbnailCache.shared.diskLimitMB
        let alert = UIAlertController(
            title: "自定义缩略图本地缓存上限",
            message: "仅缓存用于网格快速显示的小缩略图（不含预览大图与原片）。输入 0 表示关闭，范围 0 ~ 4096 MB。",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.text = "\(currentMB)"
            tf.placeholder = "例如 150"
            tf.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let raw = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let mb = Int(raw), mb >= 0 else {
                self?.showGlassToast("请输入有效的数字（MB）")
                return
            }
            let clamped = min(4096, mb)
            ImageThumbnailCache.shared.setDiskLimitMB(clamped)
            self?.tableView.reloadRows(
                at: [IndexPath(row: StorageRow.thumbnailCacheLimit.rawValue, section: Section.storage.rawValue)],
                with: .none
            )
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.refreshDiskUsage()
            }
            self?.showGlassToast(clamped == 0 ? "已关闭缩略图本地缓存" : "缓存上限已设为 \(clamped) MB")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentResetImportHistoryAlert() {
        let alert = UIAlertController(
            title: "重置已导入记录？",
            message: "仅清除 App 内的「已导入」去重标记，不会删除手机相册或相机 SD 卡中的任何照片。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "重置", style: .destructive) { [weak self] _ in
            Task { [weak self] in
                await ImportHistoryStore.shared.clearAll()
                self?.hub.notifyImportHistoryReset()
                self?.showGlassToast("已重置导入去重记录")
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentConnectionGuideAlert() {
        let msg = """
        【蓝牙自动开 Wi-Fi（LUMIX Lab · 推荐）】
        • 兼容 S5M2 / S5M2X / S9 / G9II / GH7 / S1II / S1IIE / S1RII。
        • 首次在相机进入「菜单 → 蓝牙 → 蓝牙功能 → 配对」，于「传输 → Wi-Fi」扫描配对一次即可。
        • 免费侧载 / LiveContainer 环境下，首次连接复制密码加入一次热点（开启「自动加入」）；之后户外自动连入、室内下拉控制中心点一下热点即可。
        • 若遇连接超时，请关闭 VPN（含 LocalDevVPN）及后台官方 LUMIX Lab。

        【USB-C 有线链路】
        • 相机菜单 → 设置 → IN/OUT → USB：
          1. USB 供电 = 关 (OFF)
          2. USB 模式 = PC(Storage)
        • 插 UHS-II 读卡器选择卷目录可达 150–260 MB/s。
        """
        let alert = UIAlertController(title: "Lumix 相机连接指南", message: msg, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default))
        present(alert, animated: true)
    }
}

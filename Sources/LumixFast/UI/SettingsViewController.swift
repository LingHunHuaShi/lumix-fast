import UIKit

/// Native iOS `.insetGrouped` **设置** tab hosting wireless preferences, import & cache preferences,
/// and the relocated full-screen **Debug 日志** entry.
@MainActor
public final class SettingsViewController: UITableViewController {
    private enum Section: Int, CaseIterable {
        case general
        case connection
        case storage
        case diagnostics
        case about

        var headerTitle: String? {
            switch self {
            case .general: return L10n.tr("settings.section.general")
            case .connection: return L10n.tr("settings.section.connection")
            case .storage: return L10n.tr("settings.section.storage")
            case .diagnostics: return L10n.tr("settings.section.diagnostics")
            case .about: return L10n.tr("settings.section.about")
            }
        }

        var footerTitle: String? {
            switch self {
            case .general:
                return L10n.tr("settings.footer.general")
            case .connection:
                return L10n.tr("settings.footer.connection")
            case .storage:
                return L10n.tr("settings.footer.storage")
            case .diagnostics:
                return L10n.tr("settings.footer.diagnostics")
            case .about:
                return nil
            }
        }
    }

    private enum GeneralRow: Int, CaseIterable {
        case language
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
        title = L10n.tr("tab.settings")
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
        case .general: return GeneralRow.allCases.count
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
        case .general:
            guard let row = GeneralRow(rawValue: indexPath.row) else { return cell }
            switch row {
            case .language:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "globe")
                cfg.imageProperties.tintColor = .systemBlue
                cfg.text = L10n.tr("settings.row.language")
                cell.contentConfiguration = cfg
                cell.selectionStyle = .none
                cell.accessoryView = makePopupAccessory(
                    title: L10n.currentLanguage.shortDisplayName,
                    menu: buildLanguageMenu()
                )
            }

        case .connection:
            guard let row = ConnectionRow(rawValue: indexPath.row) else { return cell }
            switch row {
            case .wifiMode:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "wifi")
                cfg.imageProperties.tintColor = .systemBlue
                cfg.text = L10n.tr("settings.row.wifi_mode")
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
                cfg.text = L10n.tr("settings.row.paired_camera")
                cfg.secondaryText = hub.labWiFiSource.bleManager.pairedCamera?.displayName ?? L10n.tr("settings.row.paired_camera.none")
                cell.contentConfiguration = cfg
                cell.accessoryType = .disclosureIndicator
            case .manualCameraIP:
                var cfg = UIListContentConfiguration.valueCell()
                cfg.image = UIImage(systemName: "network")
                cfg.imageProperties.tintColor = .systemTeal
                cfg.text = L10n.tr("settings.row.manual_ip")
                cfg.secondaryText = hub.wifiSource.configuredHost
                cell.contentConfiguration = cfg
                cell.accessoryType = .disclosureIndicator
            case .connectionGuide:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "questionmark.circle")
                cfg.imageProperties.tintColor = .systemOrange
                cfg.text = L10n.tr("settings.row.connection_guide")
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
                cfg.text = L10n.tr("settings.row.album_target")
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
                cfg.text = L10n.tr("settings.row.thumbnail_cache")
                cfg.secondaryText = (capMB == 0)
                    ? L10n.tr("settings.row.thumbnail_cache.off")
                    : L10n.tr("settings.row.thumbnail_cache.used", usedText)
                cfg.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = cfg
                cell.selectionStyle = .none
                cell.accessoryView = makePopupAccessory(
                    title: (capMB == 0) ? L10n.tr("common.off") : "\(capMB) MB",
                    menu: buildCacheLimitMenu()
                )
            case .clearThumbnailCache:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "trash")
                cfg.imageProperties.tintColor = .systemOrange
                cfg.text = L10n.tr("settings.row.clear_cache")
                cell.contentConfiguration = cfg
            case .resetImportHistory:
                var cfg = UIListContentConfiguration.cell()
                cfg.image = UIImage(systemName: "arrow.counterclockwise")
                cfg.imageProperties.tintColor = .systemRed
                cfg.text = L10n.tr("settings.row.reset_history")
                cfg.textProperties.color = .systemRed
                cell.contentConfiguration = cfg
            }

        case .diagnostics:
            var cfg = UIListContentConfiguration.valueCell()
            cfg.image = UIImage(systemName: "terminal")
            cfg.imageProperties.tintColor = .systemGreen
            cfg.text = L10n.tr("settings.row.debug_log")
            cfg.secondaryText = L10n.tr("settings.row.debug_log.count", logCount)
            cell.contentConfiguration = cfg
            cell.accessoryType = .disclosureIndicator

        case .about:
            var cfg = UIListContentConfiguration.valueCell()
            cfg.image = UIImage(systemName: "info.circle")
            cfg.imageProperties.tintColor = .secondaryLabel
            cfg.text = L10n.tr("settings.row.version")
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
        case .general:
            break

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
                showGlassToast(L10n.tr("settings.toast.cache_cleared"))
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

    private func buildLanguageMenu() -> UIMenu {
        let current = L10n.currentLanguage
        let systemAction = UIAction(
            title: AppLanguage.system.nativeDisplayName,
            state: (current == .system) ? .on : .off
        ) { _ in
            L10n.setLanguage(.system)
        }
        let concreteActions = AppLanguage.supportedLanguages.map { lang in
            UIAction(
                title: lang.nativeDisplayName,
                state: (current == lang) ? .on : .off
            ) { _ in
                L10n.setLanguage(lang)
            }
        }
        return UIMenu(
            title: L10n.tr("settings.language.menu_title"),
            children: [
                UIMenu(title: "", options: .displayInline, children: [systemAction]),
                UIMenu(title: "", options: .displayInline, children: concreteActions)
            ]
        )
    }

    private func buildWiFiModeMenu() -> UIMenu {
        let actions = WiFiConnectionMode.allCases.map { mode in
            UIAction(
                title: mode.displayTitle,
                state: (mode == hub.wifiMode) ? .on : .off
            ) { [weak self] _ in
                self?.hub.setWiFiMode(mode)
                self?.showGlassToast(L10n.tr("settings.toast.wifi_mode_set", mode.shortTitle))
            }
        }
        return UIMenu(title: L10n.tr("wifi_mode.menu_title"), children: actions)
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
                self?.showGlassToast(L10n.tr("settings.toast.album_target_set", target.displayTitle))
            }
        }
        return UIMenu(title: L10n.tr("settings.row.album_target"), children: actions)
    }

    private func buildCacheLimitMenu() -> UIMenu {
        let currentCap = ImageThumbnailCache.shared.diskLimitMB
        var actions: [UIAction] = ImageThumbnailCache.presetDiskLimitsMB.map { mb in
            let label: String
            if mb == 0 {
                label = L10n.tr("settings.cache.option_off")
            } else if mb == ImageThumbnailCache.defaultDiskLimitMB {
                label = L10n.tr("settings.cache.option_recommended", mb)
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
                self?.showGlassToast(
                    mb == 0 ? L10n.tr("settings.cache.toast_disabled") : L10n.tr("settings.cache.toast_set", mb)
                )
            }
        }
        let isCustom = !ImageThumbnailCache.presetDiskLimitsMB.contains(currentCap)
        actions.append(UIAction(
            title: isCustom ? L10n.tr("settings.cache.option_custom_current", currentCap) : L10n.tr("settings.cache.option_custom"),
            image: UIImage(systemName: "slider.horizontal.3"),
            state: isCustom ? .on : .off
        ) { [weak self] _ in
            self?.presentCustomCacheLimitAlert()
        })
        return UIMenu(title: L10n.tr("settings.cache.menu_title"), children: actions)
    }

    private func shortAlbumTitle(_ target: ImportAlbumTarget) -> String {
        switch target {
        case .lumixFast: return "LumixFast"
        case .lumixLab: return "LUMIX Lab"
        case .systemOnly: return L10n.tr("album_target.system_only_short")
        }
    }

    // MARK: - Alerts & Sheets

    private func presentPairedCameraSheet(sourceIndexPath: IndexPath) {
        let paired = hub.labWiFiSource.bleManager.pairedCamera
        let title = paired.map { L10n.tr("settings.paired_sheet.title_paired", $0.displayName) } ?? L10n.tr("settings.paired_sheet.title_unpaired")
        var lines: [String] = []
        if let paired {
            if let fw = paired.firmwareVersion, !fw.isEmpty { lines.append(L10n.tr("settings.paired_sheet.firmware", fw)) }
            if let ssid = paired.lastSSID, !ssid.isEmpty { lines.append(L10n.tr("settings.paired_sheet.ssid", ssid)) }
        } else {
            lines.append(L10n.tr("settings.paired_sheet.unpaired_hint"))
        }

        let sheet = UIAlertController(title: title, message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        if paired != nil {
            sheet.addAction(UIAlertAction(title: L10n.tr("settings.paired_sheet.reconnect"), style: .default) { [weak self] _ in
                self?.hub.labWiFiSource.reconnectBLE()
                self?.showGlassToast(L10n.tr("settings.paired_sheet.reconnecting"))
            })
            sheet.addAction(UIAlertAction(title: L10n.tr("settings.paired_sheet.unpair"), style: .destructive) { [weak self] _ in
                self?.hub.labWiFiSource.unpairCamera()
                self?.tableView.reloadRows(at: [sourceIndexPath], with: .none)
                self?.showGlassToast(L10n.tr("settings.paired_sheet.unpaired"))
            })
        }
        sheet.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: sourceIndexPath) {
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func presentManualIPAlert() {
        let alert = UIAlertController(
            title: L10n.tr("settings.manual_ip.title"),
            message: L10n.tr("wifi_flow.ip_alert.message"),
            preferredStyle: .alert
        )
        alert.addTextField { [weak self] tf in
            tf.text = self?.hub.wifiSource.configuredHost
            tf.placeholder = "192.168.54.1"
            tf.keyboardType = .decimalPad
        }
        alert.addAction(UIAlertAction(title: L10n.tr("common.restore_default"), style: .default) { [weak self] _ in
            self?.hub.wifiSource.configuredHost = LumixSSDPDiscovery.defaultHotspotIP
            self?.tableView.reloadRows(
                at: [IndexPath(row: ConnectionRow.manualCameraIP.rawValue, section: Section.connection.rawValue)],
                with: .none
            )
            self?.showGlassToast(L10n.tr("wifi_flow.ip_alert.restored"))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.save"), style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.hub.wifiSource.configuredHost = text
            self?.tableView.reloadRows(
                at: [IndexPath(row: ConnectionRow.manualCameraIP.rawValue, section: Section.connection.rawValue)],
                with: .none
            )
            self?.showGlassToast(L10n.tr("wifi_flow.ip_alert.saved", self?.hub.wifiSource.configuredHost ?? ""))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func presentCustomCacheLimitAlert() {
        let currentMB = ImageThumbnailCache.shared.diskLimitMB
        let alert = UIAlertController(
            title: L10n.tr("settings.cache.alert.title"),
            message: L10n.tr("settings.cache.alert.message"),
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.text = "\(currentMB)"
            tf.placeholder = L10n.tr("settings.cache.alert.placeholder")
            tf.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: L10n.tr("common.save"), style: .default) { [weak self] _ in
            let raw = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let mb = Int(raw), mb >= 0 else {
                self?.showGlassToast(L10n.tr("settings.cache.alert.invalid"))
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
            self?.showGlassToast(
                clamped == 0 ? L10n.tr("settings.cache.toast_disabled") : L10n.tr("settings.cache.toast_set", clamped)
            )
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func presentResetImportHistoryAlert() {
        let alert = UIAlertController(
            title: L10n.tr("settings.reset_history.title"),
            message: L10n.tr("settings.reset_history.message"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.tr("common.reset"), style: .destructive) { [weak self] _ in
            Task { [weak self] in
                await ImportHistoryStore.shared.clearAll()
                self?.hub.notifyImportHistoryReset()
                self?.showGlassToast(L10n.tr("settings.reset_history.done"))
            }
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func presentConnectionGuideAlert() {
        let alert = UIAlertController(
            title: L10n.tr("settings.guide.title"),
            message: L10n.tr("settings.guide.message"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.tr("common.got_it"), style: .default))
        present(alert, animated: true)
    }
}

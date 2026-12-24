import UIKit

/// Dedicated Wi-Fi connection flow screen pushed from `TransferHubViewController`.
///
/// - `.bluetoothLab` mode: hosts the clean grouped `LumixBLEGuideCardView`.
/// - `.manualLegacy` mode: minimal single-card direct connection with editable camera IP.
/// - Top-right Navigation Bar hosts a `?` native `.medium()` help sheet and `...` mode/device menu.
@MainActor
public final class WiFiConnectFlowViewController: UIViewController {
    private let hub: CameraSessionHub
    private let onConnected: (any CameraPhotoSource) -> Void

    private nonisolated(unsafe) var bleObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var modeObserver: (any NSObjectProtocol)?
    private var isConnectingLabWiFi = false
    private var isConnectingManualWiFi = false

    // MARK: - BLE Mode View

    private let bleGuideCard = LumixBLEGuideCardView()

    // MARK: - Manual Legacy Mode View

    private let manualScrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.alwaysBounceVertical = true
        sv.isHidden = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let manualStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 14
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let manualHeroCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let manualStatusBanner: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let manualStatusSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        ai.color = .systemBlue
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let manualStatusLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .medium)
        l.textColor = .systemBlue
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let manualHostCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let manualHostValueLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        l.textColor = .secondaryLabel
        return l
    }()

    private let manualEditIPButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .systemBlue
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 0)
        var attr = AttributedString(L10n.tr("common.edit"))
        attr.font = .systemFont(ofSize: 14.5, weight: .medium)
        cfg.attributedTitle = attr
        return UIButton(configuration: cfg)
    }()

    private let manualConnectButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("wifi_flow.manual.connect_button"),
            systemImage: "wifi",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return b
    }()

    private let manualSettingsButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("common.open_settings"),
            systemImage: "gear",
            role: .standard,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    // MARK: - Init & Lifecycle

    public init(hub: CameraSessionHub, onConnected: @escaping (any CameraPhotoSource) -> Void) {
        self.hub = hub
        self.onConnected = onConnected
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let bleObserver { NotificationCenter.default.removeObserver(bleObserver) }
        if let modeObserver { NotificationCenter.default.removeObserver(modeObserver) }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.tr("wifi_flow.title")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        setupLayout()
        setupBindings()
        observeHub()
        rebuildNavigationBarItems()
        refreshModeUI()

        if hub.wifiMode == .bluetoothLab {
            hub.labWiFiSource.startBLEIfNeeded()
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent {
            hub.wifiSource.onStateChange = nil
        }
    }

    // MARK: - Layout

    private func setupLayout() {
        bleGuideCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bleGuideCard)
        view.addSubview(manualScrollView)
        manualScrollView.addSubview(manualStack)

        // Manual Hero Card
        let manualIcon = UIImageView(image: LumixTheme.settingsIcon(systemName: "wifi", backgroundColor: .systemBlue, size: 46))
        manualIcon.translatesAutoresizingMaskIntoConstraints = false
        manualIcon.widthAnchor.constraint(equalToConstant: 46).isActive = true
        manualIcon.heightAnchor.constraint(equalToConstant: 46).isActive = true

        let manualTitle = UILabel()
        manualTitle.text = L10n.tr("wifi_flow.manual.title_short")
        manualTitle.font = .systemFont(ofSize: 19, weight: .semibold)
        manualTitle.textColor = .label
        manualTitle.textAlignment = .center

        let manualSub = UILabel()
        manualSub.text = L10n.tr("wifi_flow.manual.subtitle_short")
        manualSub.font = .systemFont(ofSize: 14, weight: .regular)
        manualSub.textColor = .secondaryLabel
        manualSub.textAlignment = .center
        manualSub.numberOfLines = 0

        let heroInner = UIStackView(arrangedSubviews: [manualIcon, manualTitle, manualSub])
        heroInner.axis = .vertical
        heroInner.alignment = .center
        heroInner.spacing = 6
        heroInner.setCustomSpacing(14, after: manualIcon)
        heroInner.translatesAutoresizingMaskIntoConstraints = false
        manualHeroCard.addSubview(heroInner)

        // Manual Status Banner
        manualStatusBanner.addSubview(manualStatusSpinner)
        manualStatusBanner.addSubview(manualStatusLabel)

        // Manual Host Row Card
        let hostKey = UILabel()
        hostKey.text = L10n.tr("wifi_flow.manual.host_label")
        hostKey.font = .systemFont(ofSize: 15, weight: .regular)
        hostKey.textColor = .label
        let hostSpacer = UIView()
        hostSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let hostRow = UIStackView(arrangedSubviews: [hostKey, hostSpacer, manualHostValueLabel, manualEditIPButton])
        hostRow.axis = .horizontal
        hostRow.alignment = .center
        hostRow.spacing = 8
        hostRow.translatesAutoresizingMaskIntoConstraints = false
        manualHostCard.addSubview(hostRow)

        manualStack.addArrangedSubview(manualHeroCard)
        manualStack.addArrangedSubview(manualStatusBanner)
        manualStack.addArrangedSubview(manualHostCard)
        manualStack.addArrangedSubview(manualConnectButton)
        manualStack.addArrangedSubview(manualSettingsButton)

        NSLayoutConstraint.activate([
            bleGuideCard.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bleGuideCard.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bleGuideCard.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bleGuideCard.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            manualScrollView.topAnchor.constraint(equalTo: view.topAnchor),
            manualScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            manualScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            manualScrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            manualScrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: manualScrollView.frameLayoutGuide.widthAnchor),

            manualStack.topAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.topAnchor, constant: 16),
            manualStack.bottomAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            manualStack.leadingAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            manualStack.trailingAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.trailingAnchor, constant: -16),

            heroInner.topAnchor.constraint(equalTo: manualHeroCard.topAnchor, constant: 24),
            heroInner.bottomAnchor.constraint(equalTo: manualHeroCard.bottomAnchor, constant: -22),
            heroInner.leadingAnchor.constraint(equalTo: manualHeroCard.leadingAnchor, constant: 20),
            heroInner.trailingAnchor.constraint(equalTo: manualHeroCard.trailingAnchor, constant: -20),

            hostRow.topAnchor.constraint(equalTo: manualHostCard.topAnchor, constant: 10),
            hostRow.bottomAnchor.constraint(equalTo: manualHostCard.bottomAnchor, constant: -10),
            hostRow.leadingAnchor.constraint(equalTo: manualHostCard.leadingAnchor, constant: 16),
            hostRow.trailingAnchor.constraint(equalTo: manualHostCard.trailingAnchor, constant: -14),

            manualStatusSpinner.leadingAnchor.constraint(equalTo: manualStatusBanner.leadingAnchor, constant: 12),
            manualStatusSpinner.centerYAnchor.constraint(equalTo: manualStatusBanner.centerYAnchor),
            manualStatusLabel.topAnchor.constraint(equalTo: manualStatusBanner.topAnchor, constant: 10),
            manualStatusLabel.bottomAnchor.constraint(equalTo: manualStatusBanner.bottomAnchor, constant: -10),
            manualStatusLabel.leadingAnchor.constraint(equalTo: manualStatusSpinner.trailingAnchor, constant: 8),
            manualStatusLabel.trailingAnchor.constraint(equalTo: manualStatusBanner.trailingAnchor, constant: -12)
        ])
    }

    private func setupBindings() {
        bleGuideCard.onStartScanTapped = { [weak self] in
            self?.hub.labWiFiSource.startScanning()
        }
        bleGuideCard.onStopScanTapped = { [weak self] in
            self?.hub.labWiFiSource.stopScanning()
        }
        bleGuideCard.onSelectCameraTapped = { [weak self] id in
            self?.hub.labWiFiSource.pairWithCamera(id: id)
        }
        bleGuideCard.onReconnectBLETapped = { [weak self] in
            self?.hub.labWiFiSource.reconnectBLE()
            self?.showGlassToast(L10n.tr("wifi_flow.toast.reconnecting_ble"))
        }
        bleGuideCard.onConnectWiFiTapped = { [weak self] in
            self?.startBluetoothWiFiConnect()
        }
        bleGuideCard.onProbeHotspotNowTapped = { [weak self] in
            self?.hub.labWiFiSource.probeHotspotNow()
            self?.showGlassToast(L10n.tr("wifi_flow.toast.probing_hotspot"))
        }
        bleGuideCard.onCancelWiFiTapped = { [weak self] in
            guard let self else { return }
            self.hub.labWiFiSource.cancelWiFiSetup()
            self.showGlassToast(L10n.tr("wifi_flow.toast.cancelled"))
        }
        bleGuideCard.onUnpairTapped = { [weak self] in
            self?.presentUnpairConfirmation()
        }
        bleGuideCard.onBandChanged = { [weak self] band in
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.hub.labWiFiSource.setWiFiFrequencyBand(band)
                    self.showGlassToast(L10n.tr("wifi_flow.toast.band_switched", band.displayName))
                } catch {
                    self.showGlassToast(L10n.tr("wifi_flow.toast.band_failed", error.localizedDescription))
                    self.bleGuideCard.render(state: self.hub.latestBLEWorkflowState)
                }
            }
        }
        bleGuideCard.onSwitchToManualModeTapped = { [weak self] in
            self?.hub.setWiFiMode(.manualLegacy)
        }
        bleGuideCard.onHelpTapped = { [weak self] in
            self?.didTapHelp()
        }
        bleGuideCard.onShowToast = { [weak self] msg in
            self?.showGlassToast(msg)
        }

        manualConnectButton.addTarget(self, action: #selector(didTapManualConnect), for: .touchUpInside)
        manualSettingsButton.addTarget(self, action: #selector(didTapOpenSettings), for: .touchUpInside)
        manualEditIPButton.addTarget(self, action: #selector(didTapEditIP), for: .touchUpInside)
    }

    private func observeHub() {
        bleObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.bleWorkflowDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.hub.wifiMode == .bluetoothLab {
                    self.bleGuideCard.render(state: self.hub.latestBLEWorkflowState)
                }
                self.rebuildNavigationBarItems()
            }
        }

        modeObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.wifiModeDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rebuildNavigationBarItems()
                self?.refreshModeUI()
            }
        }
    }

    // MARK: - Navigation Bar (? Help Sheet + Mode Popup Menu)

    private func rebuildNavigationBarItems() {
        let modeActions = WiFiConnectionMode.allCases.map { mode in
            UIAction(
                title: mode.displayTitle,
                state: (mode == hub.wifiMode) ? .on : .off
            ) { [weak self] _ in
                self?.hub.setWiFiMode(mode)
            }
        }
        let modeSection = UIMenu(title: L10n.tr("wifi_mode.menu_title"), options: .displayInline, children: modeActions)

        var toolActions: [UIAction] = []
        if hub.wifiMode == .bluetoothLab {
            toolActions.append(UIAction(title: L10n.tr("wifi_flow.menu.rescan"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                self?.hub.labWiFiSource.startScanning()
            })
            if hub.labWiFiSource.bleManager.pairedCamera != nil {
                toolActions.append(UIAction(
                    title: L10n.tr("settings.paired_sheet.unpair"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.presentUnpairConfirmation()
                })
            }
        } else {
            toolActions.append(UIAction(
                title: L10n.tr("wifi_flow.menu.set_ip", hub.wifiSource.configuredHost),
                image: UIImage(systemName: "network")
            ) { [weak self] _ in
                self?.didTapEditIP()
            })
        }

        let toolsSection = UIMenu(title: "", options: .displayInline, children: toolActions)
        let moreBtn = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: UIMenu(children: [modeSection, toolsSection])
        )
        let helpBtn = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"),
            style: .plain,
            target: self,
            action: #selector(didTapHelp)
        )
        navigationItem.rightBarButtonItems = [moreBtn, helpBtn]
    }

    private func refreshModeUI() {
        let isBLE = (hub.wifiMode == .bluetoothLab)
        bleGuideCard.isHidden = !isBLE
        manualScrollView.isHidden = isBLE

        if isBLE {
            bleGuideCard.render(state: hub.latestBLEWorkflowState)
        } else {
            manualHostValueLabel.text = hub.wifiSource.configuredHost
        }
    }

    @objc private func didTapHelp() {
        let sections = ConnectionHelpSheets.wifiSections(
            isBLEMode: hub.wifiMode == .bluetoothLab,
            configuredHost: hub.wifiSource.configuredHost
        )
        InfoSheetViewController.present(from: self, title: L10n.tr("wifi_flow.help.title"), sections: sections)
    }

    // MARK: - Connection Execution

    private func startBluetoothWiFiConnect() {
        guard !isConnectingLabWiFi else { return }
        isConnectingLabWiFi = true

        Task { [weak self] in
            guard let self else { return }
            defer { self.isConnectingLabWiFi = false }
            do {
                try await self.hub.labWiFiSource.connect()
                self.onConnected(self.hub.labWiFiSource)
            } catch CameraSourceError.cancelled {
                return
            } catch is CancellationError {
                return
            } catch {
                DebugLogger.shared.error("UI", "蓝牙-Wi-Fi 连接失败: \(error.localizedDescription)")
                self.showGlassToast(error.localizedDescription)
            }
        }
    }

    @objc private func didTapManualConnect() {
        guard !isConnectingManualWiFi else { return }
        isConnectingManualWiFi = true
        manualConnectButton.isEnabled = false
        manualStatusBanner.isHidden = false
        manualStatusSpinner.startAnimating()
        manualStatusLabel.text = L10n.tr("wifi_flow.manual.connecting", hub.wifiSource.configuredHost)

        hub.wifiSource.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.manualStatusLabel.text = state.statusSummary
                if case .awaitingCameraApproval = state {
                    self.manualStatusBanner.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.12)
                    self.manualStatusLabel.textColor = .systemOrange
                    self.manualStatusSpinner.color = .systemOrange
                } else {
                    self.manualStatusBanner.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)
                    self.manualStatusLabel.textColor = .systemBlue
                    self.manualStatusSpinner.color = .systemBlue
                }
            }
        }

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isConnectingManualWiFi = false
                self.manualConnectButton.isEnabled = true
                self.manualStatusSpinner.stopAnimating()
            }
            do {
                try await self.hub.wifiSource.connect()
                self.manualStatusBanner.isHidden = true
                self.onConnected(self.hub.wifiSource)
            } catch {
                self.manualStatusBanner.isHidden = true
                DebugLogger.shared.error("UI", "手动 Wi-Fi 连接失败: \(error.localizedDescription)")
                self.showGlassToast(error.localizedDescription)
            }
        }
    }

    @objc private func didTapOpenSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    @objc private func didTapEditIP() {
        let alert = UIAlertController(
            title: L10n.tr("wifi_flow.ip_alert.title"),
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
            self?.manualHostValueLabel.text = self?.hub.wifiSource.configuredHost
            self?.rebuildNavigationBarItems()
            self?.showGlassToast(L10n.tr("wifi_flow.ip_alert.restored"))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.save"), style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.hub.wifiSource.configuredHost = text
            self?.manualHostValueLabel.text = self?.hub.wifiSource.configuredHost
            self?.rebuildNavigationBarItems()
            self?.showGlassToast(L10n.tr("wifi_flow.ip_alert.saved", self?.hub.wifiSource.configuredHost ?? ""))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func presentUnpairConfirmation() {
        let name = hub.labWiFiSource.bleManager.pairedCamera?.displayName ?? L10n.tr("common.current_camera")
        let alert = UIAlertController(
            title: L10n.tr("wifi_flow.unpair_alert.title"),
            message: L10n.tr("wifi_flow.unpair_alert.message", name),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.tr("wifi_flow.unpair_alert.confirm"), style: .destructive) { [weak self] _ in
            self?.hub.labWiFiSource.unpairCamera()
            self?.rebuildNavigationBarItems()
            self?.showGlassToast(L10n.tr("wifi_flow.unpair_alert.done", name))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }
}

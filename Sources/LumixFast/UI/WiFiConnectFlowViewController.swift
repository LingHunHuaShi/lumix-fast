import UIKit

/// Dedicated Wi-Fi connection flow screen pushed from `TransferHubViewController`.
///
/// - In `.bluetoothLab` mode: hosts the full step-by-step `LumixBLEGuideCardView` (BLE pairing,
///   5GHz band toggle, remote Wi-Fi AP activation, password copy, and TLS-verified auto-join detection).
/// - In `.manualLegacy` mode: presents clean numbered manual hotspot instructions for older Lumix bodies.
/// - Includes a native Navigation Bar popup menu (`ellipsis.circle`) for switching Wi-Fi modes,
///   managing Bluetooth pairing, or configuring a custom camera IP.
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

    private let manualCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = 22
        v.layer.cornerCurve = .continuous
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let manualIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 38, weight: .medium)
        let iv = UIImageView(image: UIImage(systemName: "wifi", withConfiguration: cfg))
        iv.tintColor = .systemBlue
        iv.contentMode = .scaleAspectFit
        return iv
    }()

    private let manualTitleLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("wifi_flow.manual.title")
        l.font = .systemFont(ofSize: 19, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        return l
    }()

    private let manualSubtitleLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("wifi_flow.manual.subtitle")
        l.font = .systemFont(ofSize: 13, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        return l
    }()

    private let manualStatusBanner: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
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
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .systemBlue
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let manualStepsBox: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.38)
        v.layer.cornerRadius = 14
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let manualStepsLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .regular)
        l.textColor = .label
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let manualConnectButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("wifi_flow.manual.connect_button"),
            systemImage: "wifi",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let manualSettingsButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("common.open_settings"),
            systemImage: "gear",
            role: .standard,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        return b
    }()

    private let manualIPButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("wifi_flow.manual.ip_button"),
            systemImage: "network",
            role: .standard,
            tint: .label
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        return b
    }()

    private let switchToBLEButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .small
        cfg.baseForegroundColor = .systemBlue
        var attr = AttributedString(L10n.tr("wifi_flow.manual.switch_ble"))
        attr.font = .systemFont(ofSize: 13, weight: .medium)
        cfg.attributedTitle = attr
        return UIButton(configuration: cfg)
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
        rebuildModeMenu()
        refreshModeUI()

        if hub.wifiMode == .bluetoothLab {
            hub.labWiFiSource.startBLEIfNeeded()
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Clear temporary legacy state callback if leaving while not connected
        if isMovingFromParent {
            hub.wifiSource.onStateChange = nil
        }
    }

    // MARK: - Layout

    private func setupLayout() {
        bleGuideCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bleGuideCard)
        view.addSubview(manualScrollView)
        manualScrollView.addSubview(manualCard)

        manualStatusBanner.addSubview(manualStatusSpinner)
        manualStatusBanner.addSubview(manualStatusLabel)
        manualStepsBox.addSubview(manualStepsLabel)

        let secondaryRow = UIStackView(arrangedSubviews: [manualSettingsButton, manualIPButton])
        secondaryRow.axis = .horizontal
        secondaryRow.distribution = .fillEqually
        secondaryRow.spacing = 10

        let manualStack = UIStackView(arrangedSubviews: [
            manualIconView,
            manualTitleLabel,
            manualSubtitleLabel,
            manualStatusBanner,
            manualStepsBox,
            manualConnectButton,
            secondaryRow,
            switchToBLEButton
        ])
        manualStack.axis = .vertical
        manualStack.alignment = .fill
        manualStack.spacing = 12
        manualStack.setCustomSpacing(4, after: manualTitleLabel)
        manualStack.setCustomSpacing(16, after: manualSubtitleLabel)
        manualStack.setCustomSpacing(16, after: manualStepsBox)
        manualStack.translatesAutoresizingMaskIntoConstraints = false
        manualCard.addSubview(manualStack)

        NSLayoutConstraint.activate([
            bleGuideCard.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            bleGuideCard.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            bleGuideCard.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            bleGuideCard.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),

            manualScrollView.topAnchor.constraint(equalTo: view.topAnchor),
            manualScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            manualScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            manualScrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            manualScrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: manualScrollView.frameLayoutGuide.widthAnchor),

            manualCard.topAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.topAnchor, constant: 16),
            manualCard.bottomAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            manualCard.leadingAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.leadingAnchor, constant: 20),
            manualCard.trailingAnchor.constraint(equalTo: manualScrollView.contentLayoutGuide.trailingAnchor, constant: -20),

            manualStack.topAnchor.constraint(equalTo: manualCard.topAnchor, constant: 22),
            manualStack.bottomAnchor.constraint(equalTo: manualCard.bottomAnchor, constant: -18),
            manualStack.leadingAnchor.constraint(equalTo: manualCard.leadingAnchor, constant: 18),
            manualStack.trailingAnchor.constraint(equalTo: manualCard.trailingAnchor, constant: -18),

            manualStatusSpinner.leadingAnchor.constraint(equalTo: manualStatusBanner.leadingAnchor, constant: 12),
            manualStatusSpinner.centerYAnchor.constraint(equalTo: manualStatusBanner.centerYAnchor),
            manualStatusLabel.topAnchor.constraint(equalTo: manualStatusBanner.topAnchor, constant: 10),
            manualStatusLabel.bottomAnchor.constraint(equalTo: manualStatusBanner.bottomAnchor, constant: -10),
            manualStatusLabel.leadingAnchor.constraint(equalTo: manualStatusSpinner.trailingAnchor, constant: 8),
            manualStatusLabel.trailingAnchor.constraint(equalTo: manualStatusBanner.trailingAnchor, constant: -12),

            manualStepsLabel.topAnchor.constraint(equalTo: manualStepsBox.topAnchor, constant: 14),
            manualStepsLabel.bottomAnchor.constraint(equalTo: manualStepsBox.bottomAnchor, constant: -14),
            manualStepsLabel.leadingAnchor.constraint(equalTo: manualStepsBox.leadingAnchor, constant: 14),
            manualStepsLabel.trailingAnchor.constraint(equalTo: manualStepsBox.trailingAnchor, constant: -14)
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
        bleGuideCard.onShowToast = { [weak self] msg in
            self?.showGlassToast(msg)
        }

        manualConnectButton.addTarget(self, action: #selector(didTapManualConnect), for: .touchUpInside)
        manualSettingsButton.addTarget(self, action: #selector(didTapOpenSettings), for: .touchUpInside)
        manualIPButton.addTarget(self, action: #selector(didTapEditIP), for: .touchUpInside)
        switchToBLEButton.addTarget(self, action: #selector(didTapSwitchToBLE), for: .touchUpInside)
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
                self.rebuildModeMenu()
            }
        }

        modeObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.wifiModeDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rebuildModeMenu()
                self?.refreshModeUI()
            }
        }
    }

    // MARK: - Native Navigation Bar Popup Menu

    private func rebuildModeMenu() {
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
                    title: L10n.tr("wifi_flow.menu.unpair"),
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
        let menu = UIMenu(children: [modeSection, toolsSection])
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: menu
        )
    }

    private func refreshModeUI() {
        let isBLE = (hub.wifiMode == .bluetoothLab)
        bleGuideCard.isHidden = !isBLE
        manualScrollView.isHidden = isBLE

        if isBLE {
            bleGuideCard.render(state: hub.latestBLEWorkflowState)
        } else {
            refreshManualStepsText()
        }
    }

    private func refreshManualStepsText() {
        manualStepsLabel.text = L10n.tr("wifi_flow.manual.steps", hub.wifiSource.configuredHost)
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
                    self.manualStatusBanner.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.14)
                    self.manualStatusLabel.textColor = .systemOrange
                    self.manualStatusSpinner.color = .systemOrange
                } else {
                    self.manualStatusBanner.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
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

    @objc private func didTapSwitchToBLE() {
        hub.setWiFiMode(.bluetoothLab)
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
            self?.refreshManualStepsText()
            self?.rebuildModeMenu()
            self?.showGlassToast(L10n.tr("wifi_flow.ip_alert.restored"))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.save"), style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.hub.wifiSource.configuredHost = text
            self?.refreshManualStepsText()
            self?.rebuildModeMenu()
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
            self?.rebuildModeMenu()
            self?.showGlassToast(L10n.tr("wifi_flow.unpair_alert.done", name))
        })
        alert.addAction(UIAlertAction(title: L10n.tr("common.cancel"), style: .cancel))
        present(alert, animated: true)
    }
}

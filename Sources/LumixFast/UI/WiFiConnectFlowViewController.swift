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
        l.text = "手动直连相机 Wi-Fi"
        l.font = .systemFont(ofSize: 19, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        return l
    }()

    private let manualSubtitleLabel: UILabel = {
        let l = UILabel()
        l.text = "兼容 S5 / GH6 / S5M2 等全系 Lumix 相机"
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
            title: "连接 Lumix 相机",
            systemImage: "wifi",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let manualSettingsButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "打开系统设置",
            systemImage: "gear",
            role: .standard,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        return b
    }()

    private let manualIPButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "设置相机 IP",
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
        var attr = AttributedString("改用蓝牙自动开热点（LUMIX Lab 机型推荐）")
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
        title = "Wi-Fi 连接"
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
            self?.showGlassToast("正在搜索已配对相机蓝牙...")
        }
        bleGuideCard.onConnectWiFiTapped = { [weak self] in
            self?.startBluetoothWiFiConnect()
        }
        bleGuideCard.onProbeHotspotNowTapped = { [weak self] in
            self?.hub.labWiFiSource.probeHotspotNow()
            self?.showGlassToast("正在检测相机热点连通状态...")
        }
        bleGuideCard.onCancelWiFiTapped = { [weak self] in
            guard let self else { return }
            self.hub.labWiFiSource.cancelWiFiSetup()
            self.showGlassToast("已取消当前连接流程")
        }
        bleGuideCard.onUnpairTapped = { [weak self] in
            self?.presentUnpairConfirmation()
        }
        bleGuideCard.onBandChanged = { [weak self] band in
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.hub.labWiFiSource.setWiFiFrequencyBand(band)
                    self.showGlassToast("相机热点频段已切换为 \(band.displayName)")
                } catch {
                    self.showGlassToast("切换频段失败: \(error.localizedDescription)")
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
        let modeSection = UIMenu(title: "Wi-Fi 连接方式", options: .displayInline, children: modeActions)

        var toolActions: [UIAction] = []
        if hub.wifiMode == .bluetoothLab {
            toolActions.append(UIAction(title: "重新扫描并配对相机", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                self?.hub.labWiFiSource.startScanning()
            })
            if hub.labWiFiSource.bleManager.pairedCamera != nil {
                toolActions.append(UIAction(
                    title: "解除当前相机蓝牙绑定",
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.presentUnpairConfirmation()
                })
            }
        } else {
            toolActions.append(UIAction(
                title: "设置相机 IP（\(hub.wifiSource.configuredHost)）",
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
        manualStepsLabel.text = """
        操作步骤：
        1. 在 Lumix 相机菜单开启 Wi-Fi 热点（建议选择 5GHz 频段以获得最高速度）
        2. 前往 iPhone「设置 → 无线局域网」连接相机热点
        3. 返回本页点击「连接 Lumix 相机」（目标地址：\(hub.wifiSource.configuredHost)）
        4. 首次连接时请在相机屏幕上点击「是」确认授权
        """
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
        manualStatusLabel.text = "正在连接 \(hub.wifiSource.configuredHost)..."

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
            title: "设置相机 Wi-Fi IP",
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
            self?.refreshManualStepsText()
            self?.rebuildModeMenu()
            self?.showGlassToast("已恢复默认 IP: 192.168.54.1")
        })
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.hub.wifiSource.configuredHost = text
            self?.refreshManualStepsText()
            self?.rebuildModeMenu()
            self?.showGlassToast("已保存相机 IP: \(self?.hub.wifiSource.configuredHost ?? "")")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentUnpairConfirmation() {
        let name = hub.labWiFiSource.bleManager.pairedCamera?.displayName ?? "当前相机"
        let alert = UIAlertController(
            title: "解除蓝牙绑定？",
            message: "解除后将清除本地保存的「\(name)」蓝牙配对记录，下次使用需重新扫描配对。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "解除绑定", style: .destructive) { [weak self] _ in
            self?.hub.labWiFiSource.unpairCamera()
            self?.rebuildModeMenu()
            self?.showGlassToast("已解除「\(name)」蓝牙绑定")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }
}

import UIKit

/// Root screen of the **传输** tab before a camera is connected.
///
/// Minimal native iOS grouped layout: live active-session banner (when connected),
/// two crisp connection entry cards (**Wi-Fi 无线连接** and **USB-C 有线连接**),
/// and a top-right `?` native sheet for setup instructions.
@MainActor
public final class TransferHubViewController: UIViewController {
    private let hub: CameraSessionHub

    private nonisolated(unsafe) var bleObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var modeObserver: (any NSObjectProtocol)?

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.alwaysBounceVertical = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let contentStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 12
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let activeBannerCard = ActiveSessionBannerCard()
    private let wifiCard = ConnectionMethodCardView(
        iconSystemName: "wifi",
        iconTint: .systemBlue,
        title: L10n.tr("hub.wifi.title"),
        subtitle: L10n.tr("hub.wifi.subtitle_short")
    )
    private let usbCard = ConnectionMethodCardView(
        iconSystemName: "cable.connector",
        iconTint: .systemIndigo,
        title: L10n.tr("hub.usb.title"),
        subtitle: L10n.tr("hub.usb.subtitle_short")
    )

    public init(hub: CameraSessionHub) {
        self.hub = hub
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
        title = L10n.tr("tab.transfer")
        navigationItem.largeTitleDisplayMode = .always
        view.backgroundColor = .systemGroupedBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"),
            style: .plain,
            target: self,
            action: #selector(didTapHelp)
        )

        setupLayout()
        setupActions()
        observeHub()
        refreshCards()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if hub.wifiMode == .bluetoothLab {
            hub.labWiFiSource.startBLEIfNeeded()
        }
        refreshCards()
    }

    // MARK: - Layout & Bindings

    private func setupLayout() {
        view.addSubview(scrollView)
        scrollView.addSubview(contentStack)

        activeBannerCard.isHidden = true

        contentStack.addArrangedSubview(activeBannerCard)
        contentStack.addArrangedSubview(wifiCard)
        contentStack.addArrangedSubview(usbCard)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    private func setupActions() {
        wifiCard.addTarget(self, action: #selector(didTapWiFi), for: .touchUpInside)
        usbCard.addTarget(self, action: #selector(didTapUSB), for: .touchUpInside)

        activeBannerCard.onResumeTapped = { [weak self] in
            guard let self, let source = self.hub.activeConnectedSource else { return }
            self.openConnectedGallery(for: source, replaceTopFlow: false)
        }
        activeBannerCard.onDisconnectTapped = { [weak self] in
            guard let self, let source = self.hub.activeConnectedSource else { return }
            Task { [weak self] in
                await source.disconnect()
                guard let self else { return }
                self.hub.activeConnectedSource = nil
                self.refreshCards()
                self.showGlassToast(L10n.tr("hub.toast.disconnected"))
            }
        }
    }

    private func observeHub() {
        bleObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.bleWorkflowDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCards()
            }
        }

        modeObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.wifiModeDidChangeNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCards()
            }
        }
    }

    // MARK: - Live Status Rendering

    private func refreshCards() {
        if hub.wifiMode == .bluetoothLab {
            switch hub.latestBLEWorkflowState {
            case .bleReady(let telemetry, _):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.ble_ready_short", telemetry.displayName),
                    statusDotColor: .systemGreen
                )
            case .waitingForPairedCamera(let cameraName):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.waiting_short", cameraName),
                    statusDotColor: .tertiaryLabel
                )
            case .connected(let status):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.connected_short", status.friendlyName),
                    statusDotColor: .systemGreen
                )
            case .awaitingHotspotJoin(let creds, _, _):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.awaiting_short", creds.ssid),
                    statusDotColor: .systemOrange
                )
            case .scanning, .bleConnecting, .bleHandshaking, .readingCredentials, .startingCameraAP, .joiningHotspotAuto, .authenticatingHTTPS:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.connecting_short"),
                    statusDotColor: .systemBlue
                )
            case .bluetoothUnavailable:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.bt_denied_short"),
                    statusDotColor: .systemOrange
                )
            case .unpaired:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.subtitle_short"),
                    statusDotColor: nil
                )
            case .failed:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.failed_short"),
                    statusDotColor: .systemRed
                )
            }
        } else {
            wifiCard.update(
                subtitle: L10n.tr("hub.wifi.manual_short", hub.wifiSource.configuredHost),
                statusDotColor: nil
            )
        }

        Task { [weak self] in
            guard let self else { return }
            let labState = await self.hub.labWiFiSource.currentState
            let legacyState = await self.hub.wifiSource.currentState
            let ptpState = await self.hub.usbPTPSource.currentState
            let volState = await self.hub.usbStorageSource.currentState

            if case .connected(let s) = volState {
                self.usbCard.update(subtitle: L10n.tr("hub.usb.mounted_short", s.friendlyName), statusDotColor: .systemGreen)
            } else if case .connected(let s) = ptpState {
                self.usbCard.update(subtitle: L10n.tr("hub.wifi.connected_short", s.friendlyName), statusDotColor: .systemGreen)
            } else {
                self.usbCard.update(subtitle: L10n.tr("hub.usb.subtitle_short"), statusDotColor: nil)
            }

            if self.hub.wifiMode == .manualLegacy, case .connected(let s) = legacyState {
                self.wifiCard.update(subtitle: L10n.tr("hub.wifi.connected_short", s.friendlyName), statusDotColor: .systemGreen)
            }

            let candidates: [(any CameraPhotoSource, CameraConnectionState)] = [
                (self.hub.labWiFiSource, labState),
                (self.hub.wifiSource, legacyState),
                (self.hub.usbStorageSource, volState),
                (self.hub.usbPTPSource, ptpState)
            ]
            if let live = candidates.first(where: { $0.1.isConnected }) {
                self.hub.activeConnectedSource = live.0
                if case .connected(let status) = live.1 {
                    self.activeBannerCard.configure(deviceName: status.friendlyName, detail: status.endpointDescription)
                    self.activeBannerCard.isHidden = false
                }
            } else {
                self.hub.activeConnectedSource = nil
                self.activeBannerCard.isHidden = true
            }
        }
    }

    // MARK: - Actions & Navigation

    @objc private func didTapHelp() {
        let sections = ConnectionHelpSheets.wifiSections(
            isBLEMode: hub.wifiMode == .bluetoothLab,
            configuredHost: hub.wifiSource.configuredHost
        ) + ConnectionHelpSheets.usbSections()
        InfoSheetViewController.present(from: self, title: L10n.tr("hub.help.title"), sections: sections)
    }

    @objc private func didTapWiFi() {
        Task { [weak self] in
            guard let self else { return }
            let preferred = self.hub.preferredWiFiSource
            if await preferred.currentState.isConnected {
                self.openConnectedGallery(for: preferred, replaceTopFlow: false)
                return
            }
            let flowVC = WiFiConnectFlowViewController(hub: self.hub) { [weak self] connectedSource in
                self?.openConnectedGallery(for: connectedSource, replaceTopFlow: true)
            }
            self.navigationController?.pushViewController(flowVC, animated: true)
        }
    }

    @objc private func didTapUSB() {
        Task { [weak self] in
            guard let self else { return }
            if await self.hub.usbStorageSource.currentState.isConnected {
                self.openConnectedGallery(for: self.hub.usbStorageSource, replaceTopFlow: false)
                return
            }
            if await self.hub.usbPTPSource.currentState.isConnected {
                self.openConnectedGallery(for: self.hub.usbPTPSource, replaceTopFlow: false)
                return
            }
            let flowVC = USBConnectFlowViewController(hub: self.hub) { [weak self] connectedSource in
                self?.openConnectedGallery(for: connectedSource, replaceTopFlow: true)
            }
            self.navigationController?.pushViewController(flowVC, animated: true)
        }
    }

    private func openConnectedGallery(for source: any CameraPhotoSource, replaceTopFlow: Bool) {
        hub.activeConnectedSource = source
        let galleryVC = MainGalleryViewController(hub: hub, source: source) { [weak self] in
            guard let self else { return }
            self.hub.activeConnectedSource = nil
            self.navigationController?.popToViewController(self, animated: true)
        }
        guard let nav = navigationController else { return }
        if replaceTopFlow {
            nav.setViewControllers([self, galleryVC], animated: true)
        } else {
            nav.pushViewController(galleryVC, animated: true)
        }
    }
}

// MARK: - Minimal Native iOS Connection Entry Card

@MainActor
private final class ConnectionMethodCardView: UIControl {
    private let iconImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 17, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let statusDot: UIView = {
        let v = UIView()
        v.layer.cornerRadius = 4
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 8).isActive = true
        v.heightAnchor.constraint(equalToConstant: 8).isActive = true
        return v
    }()

    private let subtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 14, weight: .regular)
        l.textColor = .secondaryLabel
        l.numberOfLines = 1
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    private let chevronView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "chevron.right", withConfiguration: cfg))
        iv.tintColor = .tertiaryLabel
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }()

    init(iconSystemName: String, iconTint: UIColor, title: String, subtitle: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = LumixTheme.cardCornerRadius
        layer.cornerCurve = .continuous

        iconImageView.image = LumixTheme.settingsIcon(systemName: iconSystemName, backgroundColor: iconTint, size: 42)
        titleLabel.text = title
        subtitleLabel.text = subtitle

        let subtitleRow = UIStackView(arrangedSubviews: [statusDot, subtitleLabel])
        subtitleRow.axis = .horizontal
        subtitleRow.alignment = .center
        subtitleRow.spacing = 6
        subtitleRow.isUserInteractionEnabled = false

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleRow])
        textStack.axis = .vertical
        textStack.spacing = 3
        textStack.isUserInteractionEnabled = false
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconImageView)
        addSubview(textStack)
        addSubview(chevronView)

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 42),
            iconImageView.heightAnchor.constraint(equalToConstant: 42),

            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),

            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            textStack.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 14),
            textStack.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(subtitle: String, statusDotColor: UIColor?) {
        subtitleLabel.text = subtitle
        if let color = statusDotColor {
            statusDot.backgroundColor = color
            statusDot.isHidden = false
        } else {
            statusDot.isHidden = true
        }
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
                self.alpha = self.isHighlighted ? 0.85 : 1.0
            }
        }
    }
}

// MARK: - Active Session Banner Card

@MainActor
private final class ActiveSessionBannerCard: UIView {
    var onResumeTapped: (() -> Void)?
    var onDisconnectTapped: (() -> Void)?

    private let dotView: UIView = {
        let v = UIView()
        v.backgroundColor = .systemGreen
        v.layer.cornerRadius = 4
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 8).isActive = true
        v.heightAnchor.constraint(equalToConstant: 8).isActive = true
        return v
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 15, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let detailLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 12.5, weight: .regular)
        l.textColor = .secondaryLabel
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    private let resumeButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("hub.active_banner.enter"), role: .prominent, tint: .systemBlue, compact: true)
    }()

    private let disconnectButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.disconnect"), role: .standard, tint: .secondaryLabel, compact: true)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = LumixTheme.cardCornerRadius
        layer.cornerCurve = .continuous

        let header = UIStackView(arrangedSubviews: [dotView, titleLabel])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 7

        let leftStack = UIStackView(arrangedSubviews: [header, detailLabel])
        leftStack.axis = .vertical
        leftStack.spacing = 2

        let btnRow = UIStackView(arrangedSubviews: [resumeButton, disconnectButton])
        btnRow.axis = .horizontal
        btnRow.spacing = 8

        let root = UIStackView(arrangedSubviews: [leftStack, btnRow])
        root.axis = .horizontal
        root.alignment = .center
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])

        resumeButton.addTarget(self, action: #selector(didTapResume), for: .touchUpInside)
        disconnectButton.addTarget(self, action: #selector(didTapDisconnect), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(deviceName: String, detail: String) {
        titleLabel.text = deviceName
        detailLabel.text = detail.isEmpty ? L10n.tr("hub.session_active") : detail
    }

    @objc private func didTapResume() { onResumeTapped?() }
    @objc private func didTapDisconnect() { onDisconnectTapped?() }
}

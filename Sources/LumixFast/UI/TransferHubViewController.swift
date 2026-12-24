import UIKit

/// Root screen of the **传输** tab before a camera is connected.
///
/// Displays two clean, native iOS connection entry cards (**Wi-Fi 无线连接** and **USB-C 有线连接**),
/// reflects live Bluetooth auto-reconnect status at a glance, and pushes the corresponding step-by-step
/// connection workflow before transitioning smoothly into the photo transfer gallery.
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
        s.spacing = 14
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let introLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("hub.intro")
        l.font = .preferredFont(forTextStyle: .subheadline)
        l.textColor = .secondaryLabel
        l.numberOfLines = 0
        return l
    }()

    private let activeBannerCard = ActiveSessionBannerCard()
    private let wifiCard = ConnectionMethodCardView(
        iconSystemName: "wifi",
        iconTint: .systemBlue,
        title: L10n.tr("hub.wifi.title"),
        subtitle: L10n.tr("hub.wifi.subtitle_default")
    )
    private let usbCard = ConnectionMethodCardView(
        iconSystemName: "cable.connector",
        iconTint: .systemIndigo,
        title: L10n.tr("hub.usb.title"),
        subtitle: L10n.tr("hub.usb.subtitle_default")
    )

    private let footerLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("hub.footer")
        l.font = .preferredFont(forTextStyle: .footnote)
        l.textColor = .tertiaryLabel
        l.numberOfLines = 0
        return l
    }()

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

        contentStack.addArrangedSubview(introLabel)
        contentStack.setCustomSpacing(18, after: introLabel)
        contentStack.addArrangedSubview(activeBannerCard)
        contentStack.addArrangedSubview(wifiCard)
        contentStack.addArrangedSubview(usbCard)
        contentStack.setCustomSpacing(18, after: usbCard)
        contentStack.addArrangedSubview(footerLabel)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -20)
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
        // 1. Update Wi-Fi entry card subtitle & live status badge
        if hub.wifiMode == .bluetoothLab {
            switch hub.latestBLEWorkflowState {
            case .bleReady(let telemetry, _):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.ble_ready.subtitle", telemetry.displayName),
                    badgeText: L10n.tr("hub.wifi.ble_ready.badge"),
                    badgeTint: .systemGreen
                )
            case .waitingForPairedCamera(let cameraName):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.waiting.subtitle", cameraName),
                    badgeText: L10n.tr("hub.wifi.waiting.badge"),
                    badgeTint: .secondaryLabel
                )
            case .connected(let status):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.connected.subtitle", status.friendlyName),
                    badgeText: L10n.tr("common.connected"),
                    badgeTint: .systemGreen
                )
            case .awaitingHotspotJoin(let creds, _, _):
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.awaiting_join.subtitle", creds.ssid),
                    badgeText: L10n.tr("hub.wifi.awaiting_join.badge"),
                    badgeTint: .systemOrange
                )
            case .scanning, .bleConnecting, .bleHandshaking, .readingCredentials, .startingCameraAP, .joiningHotspotAuto, .authenticatingHTTPS:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.in_progress.subtitle"),
                    badgeText: L10n.tr("common.connecting"),
                    badgeTint: .systemBlue
                )
            case .bluetoothUnavailable:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.bt_unavailable.subtitle"),
                    badgeText: L10n.tr("hub.wifi.bt_unavailable.badge"),
                    badgeTint: .systemOrange
                )
            case .unpaired:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.unpaired.subtitle"),
                    badgeText: L10n.tr("hub.wifi.unpaired.badge"),
                    badgeTint: .systemBlue
                )
            case .failed:
                wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.failed.subtitle"),
                    badgeText: L10n.tr("hub.wifi.failed.badge"),
                    badgeTint: .systemRed
                )
            }
        } else {
            wifiCard.update(
                subtitle: L10n.tr("hub.wifi.manual.subtitle", hub.wifiSource.configuredHost),
                badgeText: L10n.tr("hub.wifi.manual.badge"),
                badgeTint: .secondaryLabel
            )
        }

        // 2. Check live connection state across sources to keep active banner & USB badge accurate
        Task { [weak self] in
            guard let self else { return }
            let labState = await self.hub.labWiFiSource.currentState
            let legacyState = await self.hub.wifiSource.currentState
            let ptpState = await self.hub.usbPTPSource.currentState
            let volState = await self.hub.usbStorageSource.currentState

            if case .connected(let s) = volState {
                self.usbCard.update(
                    subtitle: L10n.tr("hub.usb.mounted.subtitle", s.friendlyName),
                    badgeText: L10n.tr("common.connected"),
                    badgeTint: .systemGreen
                )
            } else if case .connected(let s) = ptpState {
                self.usbCard.update(
                    subtitle: L10n.tr("hub.usb.ptp_connected.subtitle", s.friendlyName),
                    badgeText: L10n.tr("common.connected"),
                    badgeTint: .systemGreen
                )
            } else {
                self.usbCard.update(
                    subtitle: L10n.tr("hub.usb.idle.subtitle"),
                    badgeText: L10n.tr("hub.usb.idle.badge"),
                    badgeTint: .systemIndigo
                )
            }

            if self.hub.wifiMode == .manualLegacy, case .connected(let s) = legacyState {
                self.wifiCard.update(
                    subtitle: L10n.tr("hub.wifi.manual_connected.subtitle", s.friendlyName),
                    badgeText: L10n.tr("common.connected"),
                    badgeTint: .systemGreen
                )
            }

            // Detect any currently active connected source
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

// MARK: - Native iOS Connection Method Card

@MainActor
private final class ConnectionMethodCardView: UIControl {
    private let iconBadgeView: UIView = {
        let v = UIView()
        v.layer.cornerRadius = 14
        v.layer.cornerCurve = .continuous
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let iconImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.tintColor = .white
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

    private let badgeLabel: PaddingPillLabel = {
        let l = PaddingPillLabel()
        l.font = .systemFont(ofSize: 11, weight: .semibold)
        l.isHidden = true
        l.setContentHuggingPriority(.required, for: .horizontal)
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        return l
    }()

    private let subtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .regular)
        l.textColor = .secondaryLabel
        l.numberOfLines = 0
        return l
    }()

    private let chevronView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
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
        layer.cornerRadius = 20
        layer.cornerCurve = .continuous

        iconBadgeView.backgroundColor = iconTint
        let symCfg = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        iconImageView.image = UIImage(systemName: iconSystemName, withConfiguration: symCfg)
        titleLabel.text = title
        subtitleLabel.text = subtitle

        iconBadgeView.addSubview(iconImageView)

        let titleRow = UIStackView(arrangedSubviews: [titleLabel, badgeLabel, UIView()])
        titleRow.axis = .horizontal
        titleRow.alignment = .center
        titleRow.spacing = 8
        titleRow.isUserInteractionEnabled = false

        let textStack = UIStackView(arrangedSubviews: [titleRow, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 5
        textStack.isUserInteractionEnabled = false
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconBadgeView)
        addSubview(textStack)
        addSubview(chevronView)

        NSLayoutConstraint.activate([
            iconBadgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconBadgeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadgeView.widthAnchor.constraint(equalToConstant: 48),
            iconBadgeView.heightAnchor.constraint(equalToConstant: 48),

            iconImageView.centerXAnchor.constraint(equalTo: iconBadgeView.centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: iconBadgeView.centerYAnchor),

            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),

            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            textStack.leadingAnchor.constraint(equalTo: iconBadgeView.trailingAnchor, constant: 14),
            textStack.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(subtitle: String, badgeText: String?, badgeTint: UIColor) {
        subtitleLabel.text = subtitle
        if let badgeText, !badgeText.isEmpty {
            badgeLabel.isHidden = false
            badgeLabel.text = badgeText
            badgeLabel.textColor = badgeTint
            badgeLabel.backgroundColor = badgeTint.withAlphaComponent(0.14)
        } else {
            badgeLabel.isHidden = true
        }
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
                self.alpha = self.isHighlighted ? 0.88 : 1.0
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
        v.layer.cornerRadius = 4.5
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 9).isActive = true
        v.heightAnchor.constraint(equalToConstant: 9).isActive = true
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
        return l
    }()

    private let resumeButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("hub.active_banner.enter"), role: .prominent, tint: .systemGreen, compact: true)
    }()

    private let disconnectButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.disconnect"), role: .standard, tint: .secondaryLabel, compact: true)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = UIColor.systemGreen.withAlphaComponent(0.12)
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous

        let header = UIStackView(arrangedSubviews: [dotView, titleLabel])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 8

        let leftStack = UIStackView(arrangedSubviews: [header, detailLabel])
        leftStack.axis = .vertical
        leftStack.spacing = 3

        let btnRow = UIStackView(arrangedSubviews: [resumeButton, disconnectButton])
        btnRow.axis = .horizontal
        btnRow.spacing = 8

        let root = UIStackView(arrangedSubviews: [leftStack, btnRow])
        root.axis = .vertical
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16)
        ])

        resumeButton.addTarget(self, action: #selector(didTapResume), for: .touchUpInside)
        disconnectButton.addTarget(self, action: #selector(didTapDisconnect), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(deviceName: String, detail: String) {
        titleLabel.text = L10n.tr("hub.active_banner.title", deviceName)
        detailLabel.text = detail
    }

    @objc private func didTapResume() { onResumeTapped?() }
    @objc private func didTapDisconnect() { onDisconnectTapped?() }
}

@MainActor
private final class PaddingPillLabel: UILabel {
    private let insets = UIEdgeInsets(top: 3, left: 7, bottom: 3, right: 7)

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let base = super.intrinsicContentSize
        return CGSize(
            width: base.width + insets.left + insets.right,
            height: base.height + insets.top + insets.bottom
        )
    }
}

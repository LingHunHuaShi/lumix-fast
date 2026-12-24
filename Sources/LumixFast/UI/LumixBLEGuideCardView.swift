import UIKit
import UniformTypeIdentifiers

/// Clean native iOS grouped workflow view for the LUMIX Lab Bluetooth -> Wi-Fi connection pipeline.
///
/// Follows iOS 26 HIG strictly: zero Liquid Glass on content cards, clean `.secondarySystemGroupedBackground`
/// surfaces, a thin 3-segment progress bar, concise 1–2 line daily status copy, and progressive disclosure
/// via the `?` help sheet for verbose camera menu / VPN / LiveContainer instructions.
@MainActor
public final class LumixBLEGuideCardView: UIView {
    // MARK: - Callbacks

    public var onStartScanTapped: (() -> Void)?
    public var onStopScanTapped: (() -> Void)?
    public var onSelectCameraTapped: ((UUID) -> Void)?
    public var onReconnectBLETapped: (() -> Void)?
    public var onConnectWiFiTapped: (() -> Void)?
    public var onProbeHotspotNowTapped: (() -> Void)?
    public var onCancelWiFiTapped: (() -> Void)?
    public var onUnpairTapped: (() -> Void)?
    public var onBandChanged: ((LumixLabFrequencyBand) -> Void)?
    public var onSwitchToManualModeTapped: (() -> Void)?
    public var onHelpTapped: (() -> Void)?
    public var onShowToast: ((String) -> Void)?

    // MARK: - UI Hierarchy

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.alwaysBounceVertical = true
        sv.showsVerticalScrollIndicator = false
        sv.backgroundColor = .clear
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let rootStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 14
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    // Thin 3-segment progress bar + caption
    private let progressBar = StepProgressBarView()

    // Main status card (native grouped surface, zero nested glass)
    private let heroCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let heroIconView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.widthAnchor.constraint(equalToConstant: 46).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return iv
    }()

    private let heroSpinnerBox: UIView = {
        let v = UIView()
        v.backgroundColor = .tertiarySystemFill
        v.layer.cornerRadius = 11
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 46).isActive = true
        v.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return v
    }()

    private let heroSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 19, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        l.numberOfLines = 2
        return l
    }()

    private let subtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 14, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.numberOfLines = 0
        return l
    }()

    private let metaLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        l.textColor = .tertiaryLabel
        l.textAlignment = .center
        l.isHidden = true
        return l
    }()

    // Subtle live probing row (shown inside awaitingHotspotJoin)
    private let liveStatusRow: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let liveSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.76, y: 0.76)
        ai.color = .systemBlue
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let liveLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .systemBlue
        l.numberOfLines = 2
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    // Clean grouped setting row for Wi-Fi frequency band (shown in bleReady)
    private let bandCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let bandTitleLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("ble_guide.band.title")
        l.font = .systemFont(ofSize: 15, weight: .regular)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let bandPopupButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .systemBlue
        cfg.indicator = .popup
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 2)
        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }()

    // Clean grouped 2-row credentials card (shown in awaitingHotspotJoin)
    private let credentialsCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let ssidValueLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .right
        return l
    }()

    private let passwordValueLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let togglePasswordButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(systemName: "eye")
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .secondaryLabel
        return UIButton(configuration: cfg)
    }()

    private let copyPasswordInlineButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .capsule
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .systemBlue
        cfg.baseBackgroundColor = .systemBlue
        var attr = AttributedString(L10n.tr("common.copy"))
        attr.font = .systemFont(ofSize: 12.5, weight: .semibold)
        cfg.attributedTitle = attr
        return UIButton(configuration: cfg)
    }()

    // Discovered cameras grouped list (shown during scanning)
    private let discoveredCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = LumixTheme.cardCornerRadius
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let discoveredListStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 0
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    // Primary + Secondary action controls
    private let primaryButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("ble.action.scan_short"),
            systemImage: "magnifyingglass",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return b
    }()

    private let secondaryActionRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.distribution = .fillEqually
        s.spacing = 10
        s.isHidden = true
        return s
    }()

    private let secondaryLeftButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("common.system_settings"),
            systemImage: "gear",
            role: .standard,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    private let secondaryRightButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("ble_guide.action.probe_now"),
            systemImage: "arrow.clockwise",
            role: .standard,
            tint: .label
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    private let helpLinkButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .small
        cfg.baseForegroundColor = .secondaryLabel
        cfg.image = UIImage(systemName: "questionmark.circle")
        cfg.imagePadding = 5
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let b = UIButton(configuration: cfg)
        b.isHidden = true
        return b
    }()

    // MARK: - Internal State

    private var currentState: LumixLabWorkflowState = .unpaired
    private var currentCredentials: LumixLabWiFiCredentials?
    private var isPasswordRevealed = false
    private var primaryActionKind: PrimaryAction = .startScan
    private var secondaryLeftKind: SecondaryAction = .openSettings
    private var secondaryRightKind: SecondaryAction = .probeNow

    private enum PrimaryAction {
        case openSettings
        case startScan
        case stopScan
        case reconnectBLE
        case connectWiFi
        case copyPassword
        case cancelWiFi
        case retryWiFi
    }

    private enum SecondaryAction {
        case openSettings
        case probeNow
        case cancelWiFi
        case copyPassword
        case rescan
        case switchManual
    }

    // MARK: - Init

    public override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setupLayout()
        setupActions()
        render(state: .unpaired)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    private func setupLayout() {
        addSubview(scrollView)
        scrollView.addSubview(rootStack)

        heroSpinnerBox.addSubview(heroSpinner)

        let heroStack = UIStackView(arrangedSubviews: [
            heroIconView,
            heroSpinnerBox,
            titleLabel,
            subtitleLabel,
            metaLabel
        ])
        heroStack.axis = .vertical
        heroStack.alignment = .center
        heroStack.spacing = 6
        heroStack.setCustomSpacing(14, after: heroIconView)
        heroStack.setCustomSpacing(14, after: heroSpinnerBox)
        heroStack.translatesAutoresizingMaskIntoConstraints = false
        heroCard.addSubview(heroStack)

        liveStatusRow.addSubview(liveSpinner)
        liveStatusRow.addSubview(liveLabel)

        bandCard.addSubview(bandTitleLabel)
        bandCard.addSubview(bandPopupButton)

        // Credentials 2-row native grouped card
        let ssidKey = UILabel()
        ssidKey.text = L10n.tr("ble.creds.ssid_short")
        ssidKey.font = .systemFont(ofSize: 15, weight: .regular)
        ssidKey.textColor = .secondaryLabel
        ssidKey.setContentHuggingPriority(.required, for: .horizontal)

        let ssidRow = UIStackView(arrangedSubviews: [ssidKey, ssidValueLabel])
        ssidRow.axis = .horizontal
        ssidRow.alignment = .center
        ssidRow.spacing = 12

        let passKey = UILabel()
        passKey.text = L10n.tr("ble.creds.password_short")
        passKey.font = .systemFont(ofSize: 15, weight: .regular)
        passKey.textColor = .secondaryLabel
        passKey.setContentHuggingPriority(.required, for: .horizontal)

        let passControls = UIStackView(arrangedSubviews: [passwordValueLabel, togglePasswordButton, copyPasswordInlineButton])
        passControls.axis = .horizontal
        passControls.alignment = .center
        passControls.spacing = 6

        let passSpacer = UIView()
        passSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let passRow = UIStackView(arrangedSubviews: [passKey, passSpacer, passControls])
        passRow.axis = .horizontal
        passRow.alignment = .center
        passRow.spacing = 8

        let credDivider = UIView()
        credDivider.backgroundColor = .separator
        credDivider.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        let credStack = UIStackView(arrangedSubviews: [ssidRow, credDivider, passRow])
        credStack.axis = .vertical
        credStack.spacing = 12
        credStack.translatesAutoresizingMaskIntoConstraints = false
        credentialsCard.addSubview(credStack)

        discoveredCard.addSubview(discoveredListStack)

        secondaryActionRow.addArrangedSubview(secondaryLeftButton)
        secondaryActionRow.addArrangedSubview(secondaryRightButton)

        rootStack.addArrangedSubview(progressBar)
        rootStack.addArrangedSubview(heroCard)
        rootStack.addArrangedSubview(liveStatusRow)
        rootStack.addArrangedSubview(bandCard)
        rootStack.addArrangedSubview(credentialsCard)
        rootStack.addArrangedSubview(discoveredCard)
        rootStack.addArrangedSubview(primaryButton)
        rootStack.addArrangedSubview(secondaryActionRow)
        rootStack.addArrangedSubview(helpLinkButton)

        rootStack.setCustomSpacing(18, after: discoveredCard)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            rootStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            rootStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            rootStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            rootStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),

            heroSpinner.centerXAnchor.constraint(equalTo: heroSpinnerBox.centerXAnchor),
            heroSpinner.centerYAnchor.constraint(equalTo: heroSpinnerBox.centerYAnchor),

            heroStack.topAnchor.constraint(equalTo: heroCard.topAnchor, constant: 24),
            heroStack.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: -22),
            heroStack.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: 20),
            heroStack.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -20),

            liveSpinner.leadingAnchor.constraint(equalTo: liveStatusRow.leadingAnchor, constant: 14),
            liveSpinner.centerYAnchor.constraint(equalTo: liveStatusRow.centerYAnchor),
            liveLabel.topAnchor.constraint(equalTo: liveStatusRow.topAnchor, constant: 11),
            liveLabel.bottomAnchor.constraint(equalTo: liveStatusRow.bottomAnchor, constant: -11),
            liveLabel.leadingAnchor.constraint(equalTo: liveSpinner.trailingAnchor, constant: 10),
            liveLabel.trailingAnchor.constraint(equalTo: liveStatusRow.trailingAnchor, constant: -14),

            bandTitleLabel.leadingAnchor.constraint(equalTo: bandCard.leadingAnchor, constant: 16),
            bandTitleLabel.centerYAnchor.constraint(equalTo: bandCard.centerYAnchor),
            bandPopupButton.topAnchor.constraint(equalTo: bandCard.topAnchor, constant: 7),
            bandPopupButton.bottomAnchor.constraint(equalTo: bandCard.bottomAnchor, constant: -7),
            bandPopupButton.trailingAnchor.constraint(equalTo: bandCard.trailingAnchor, constant: -12),
            bandPopupButton.leadingAnchor.constraint(greaterThanOrEqualTo: bandTitleLabel.trailingAnchor, constant: 8),

            credStack.topAnchor.constraint(equalTo: credentialsCard.topAnchor, constant: 14),
            credStack.bottomAnchor.constraint(equalTo: credentialsCard.bottomAnchor, constant: -14),
            credStack.leadingAnchor.constraint(equalTo: credentialsCard.leadingAnchor, constant: 16),
            credStack.trailingAnchor.constraint(equalTo: credentialsCard.trailingAnchor, constant: -16),

            discoveredListStack.topAnchor.constraint(equalTo: discoveredCard.topAnchor),
            discoveredListStack.bottomAnchor.constraint(equalTo: discoveredCard.bottomAnchor),
            discoveredListStack.leadingAnchor.constraint(equalTo: discoveredCard.leadingAnchor),
            discoveredListStack.trailingAnchor.constraint(equalTo: discoveredCard.trailingAnchor)
        ])
    }

    private func setupActions() {
        primaryButton.addTarget(self, action: #selector(didTapPrimary), for: .touchUpInside)
        secondaryLeftButton.addTarget(self, action: #selector(didTapSecondaryLeft), for: .touchUpInside)
        secondaryRightButton.addTarget(self, action: #selector(didTapSecondaryRight), for: .touchUpInside)
        togglePasswordButton.addTarget(self, action: #selector(didTapTogglePassword), for: .touchUpInside)
        copyPasswordInlineButton.addTarget(self, action: #selector(didTapCopyPassword), for: .touchUpInside)
        helpLinkButton.addTarget(self, action: #selector(didTapHelp), for: .touchUpInside)
    }

    // MARK: - Rendering

    public func render(state: LumixLabWorkflowState) {
        currentState = state

        // Reset optional views
        heroSpinner.stopAnimating()
        heroSpinnerBox.isHidden = true
        heroIconView.isHidden = false
        metaLabel.isHidden = true
        liveSpinner.stopAnimating()
        liveStatusRow.isHidden = true
        bandCard.isHidden = true
        credentialsCard.isHidden = true
        discoveredCard.isHidden = true
        secondaryActionRow.isHidden = true
        helpLinkButton.isHidden = true

        switch state {
        case .bluetoothUnavailable(let reason):
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.bt_perm"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "exclamationmark.triangle.fill", backgroundColor: .systemOrange, size: 46)
            titleLabel.text = L10n.tr("ble.title.bt_perm")
            subtitleLabel.text = reason
            primaryActionKind = .openSettings
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.open_settings"), systemImage: "gear", role: .prominent, tint: .systemBlue)
            secondaryLeftKind = .switchManual
            LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("ble.action.switch_manual"), systemImage: "wifi", role: .standard, tint: .systemBlue)
            secondaryRightKind = .rescan
            LiquidGlass.configure(secondaryRightButton, title: L10n.tr("common.retry"), systemImage: "arrow.clockwise", role: .standard, tint: .label)
            secondaryActionRow.isHidden = false

        case .unpaired:
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.first_pair"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "dot.radiowaves.left.and.right", backgroundColor: .systemBlue, size: 46)
            titleLabel.text = L10n.tr("ble.title.pair_camera")
            subtitleLabel.text = L10n.tr("ble.sub.pair_camera")
            primaryActionKind = .startScan
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble.action.scan_short"), systemImage: "magnifyingglass", role: .prominent, tint: .systemBlue)
            setHelpLink(title: L10n.tr("ble.help.pairing_path"))

        case .scanning(let discovered):
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.scanning"))
            showHeroSpinner()
            titleLabel.text = discovered.isEmpty ? L10n.tr("ble.title.scanning") : L10n.tr("ble.title.found_count", discovered.count)
            subtitleLabel.text = discovered.isEmpty
                ? L10n.tr("ble.sub.scan_empty")
                : L10n.tr("ble.sub.scan_found")
            rebuildDiscoveredList(discovered)
            discoveredCard.isHidden = false
            primaryActionKind = .stopScan
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.stop_scan"), role: .standard, tint: .label)
            setHelpLink(title: L10n.tr("ble.help.not_found"))

        case .bleConnecting(let cameraName, let isFirst):
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.connecting"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.connecting", cameraName)
            subtitleLabel.text = isFirst ? L10n.tr("ble_guide.connecting.badge_first") : L10n.tr("ble_guide.connecting.badge_auto")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .bleHandshaking(let cameraName, let isFirst):
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.handshake"))
            showHeroSpinner()
            titleLabel.text = isFirst ? L10n.tr("ble.title.confirm_on_camera") : L10n.tr("ble.title.syncing", cameraName)
            subtitleLabel.text = isFirst
                ? L10n.tr("ble.sub.handshake_first")
                : L10n.tr("ble.sub.handshake_auto")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .waitingForPairedCamera(let cameraName):
            progressBar.configure(activeStep: 1, completedCount: 0, caption: L10n.tr("ble.step.waiting"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.waiting_power", cameraName)
            subtitleLabel.text = L10n.tr("ble.sub.waiting_power")
            primaryActionKind = .reconnectBLE
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.reconnect_ble"), systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
            setHelpLink(title: L10n.tr("ble.help.timeout"))

        case .bleReady(let telemetry, let hasOnce):
            progressBar.configure(activeStep: 2, completedCount: 1, caption: L10n.tr("ble.step.start_ap"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "checkmark", backgroundColor: .systemGreen, size: 46)
            titleLabel.text = L10n.tr("ble.title.ready", telemetry.displayName)
            subtitleLabel.text = hasOnce
                ? L10n.tr("ble.sub.ready_returning")
                : L10n.tr("ble.sub.ready_first")

            var metaParts: [String] = []
            if let fw = telemetry.firmwareVersion, !fw.isEmpty { metaParts.append(L10n.tr("ble.meta.firmware", fw)) }
            let slots = telemetry.sdCardSlots.filter(\.isInserted).map(\.name)
            if !slots.isEmpty { metaParts.append(slots.joined(separator: " + ")) }
            if !metaParts.isEmpty {
                metaLabel.text = metaParts.joined(separator: " · ")
                metaLabel.isHidden = false
            }

            if let band = telemetry.frequencyBand {
                bandCard.isHidden = false
                configureBandPopupMenu(currentBand: band)
            }

            primaryActionKind = .connectWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble.action.start_wifi_short"), systemImage: "wifi", role: .prominent, tint: .systemBlue)

        case .readingCredentials(let cameraName):
            progressBar.configure(activeStep: 2, completedCount: 1, caption: L10n.tr("ble.step.reading_creds"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.reading_creds")
            subtitleLabel.text = L10n.tr("ble.sub.reading_creds", cameraName)
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .startingCameraAP(let cameraName, let ssid):
            progressBar.configure(activeStep: 2, completedCount: 1, caption: L10n.tr("ble.step.waking_ap"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.starting_ap")
            subtitleLabel.text = L10n.tr("ble.sub.starting_ap", cameraName, ssid)
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .joiningHotspotAuto(let ssid):
            progressBar.configure(activeStep: 3, completedCount: 2, caption: L10n.tr("ble.step.joining"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.joining", ssid)
            subtitleLabel.text = L10n.tr("ble.sub.joining")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.cancel_and_close_ap"), role: .standard, tint: .secondaryLabel)

        case .awaitingHotspotJoin(let creds, let isFirstTime, _):
            currentCredentials = creds
            progressBar.configure(activeStep: 3, completedCount: 2, caption: L10n.tr("ble.step.awaiting_join"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "wifi", backgroundColor: .systemBlue, size: 46)
            titleLabel.text = L10n.tr("ble.title.hotspot_on")
            subtitleLabel.text = isFirstTime
                ? L10n.tr("ble.sub.hotspot_first")
                : L10n.tr("ble.sub.hotspot_returning")

            liveStatusRow.isHidden = false
            liveSpinner.startAnimating()
            liveLabel.text = L10n.tr("ble.live.probing", creds.ssid)

            credentialsCard.isHidden = false
            ssidValueLabel.text = creds.ssid
            refreshPasswordLabel()

            if isFirstTime {
                primaryActionKind = .copyPassword
                LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.creds.copy_password"), systemImage: "doc.on.doc.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("common.system_settings"), systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .probeNow
                LiquidGlass.configure(secondaryRightButton, title: L10n.tr("ble_guide.action.probe_now"), systemImage: "checkmark.circle", role: .standard, tint: .systemGreen)
            } else {
                primaryActionKind = .retryWiFi
                LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.joined_probe_now"), systemImage: "bolt.horizontal.circle.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("common.system_settings"), systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .cancelWiFi
                LiquidGlass.configure(secondaryRightButton, title: L10n.tr("ble.action.close_ap_short"), systemImage: "xmark.circle", role: .standard, tint: .systemRed)
            }
            secondaryActionRow.isHidden = false
            setHelpLink(title: L10n.tr("ble.help.hotspot_stuck"))

        case .authenticatingHTTPS(let host, let ssid):
            progressBar.configure(activeStep: 3, completedCount: 2, caption: L10n.tr("ble.step.auth"))
            showHeroSpinner()
            titleLabel.text = L10n.tr("ble.title.authenticating")
            subtitleLabel.text = L10n.tr("ble.sub.authenticating", ssid, host)
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .connected(let status):
            progressBar.configure(activeStep: 3, completedCount: 3, caption: L10n.tr("common.connected"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "checkmark", backgroundColor: .systemGreen, size: 46)
            titleLabel.text = L10n.tr("ble.title.connected", status.friendlyName)
            subtitleLabel.text = L10n.tr("ble.sub.opening_gallery")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble.action.disconnect_short"), role: .standard, tint: .label)

        case .failed(let message, let hint, let canRetryWiFi):
            progressBar.configure(activeStep: 2, completedCount: 1, caption: L10n.tr("ble_guide.failed.title"))
            heroIconView.image = LumixTheme.settingsIcon(systemName: "exclamationmark.triangle.fill", backgroundColor: .systemRed, size: 46)
            titleLabel.text = L10n.tr("ble_guide.failed.title")
            subtitleLabel.text = hint ?? message
            primaryActionKind = canRetryWiFi ? .retryWiFi : .reconnectBLE
            LiquidGlass.configure(
                primaryButton,
                title: canRetryWiFi ? L10n.tr("ble.action.retry_wifi_short") : L10n.tr("ble_guide.action.reconnect_short"),
                systemImage: "arrow.clockwise",
                role: .prominent,
                tint: .systemBlue
            )
            secondaryLeftKind = .rescan
            LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("ble.action.repair_short"), systemImage: "magnifyingglass", role: .standard, tint: .systemBlue)
            secondaryRightKind = .openSettings
            LiquidGlass.configure(secondaryRightButton, title: L10n.tr("common.system_settings"), systemImage: "gear", role: .standard, tint: .label)
            secondaryActionRow.isHidden = false
            setHelpLink(title: L10n.tr("ble.help.troubleshoot"))
        }
    }

    private func showHeroSpinner() {
        heroIconView.isHidden = true
        heroSpinnerBox.isHidden = false
        heroSpinner.startAnimating()
    }

    private func setHelpLink(title: String) {
        var cfg = helpLinkButton.configuration ?? .plain()
        var attr = AttributedString(title)
        attr.font = .systemFont(ofSize: 13, weight: .medium)
        cfg.attributedTitle = attr
        helpLinkButton.configuration = cfg
        helpLinkButton.isHidden = false
    }

    private func rebuildDiscoveredList(_ cameras: [LumixLabDiscoveredCamera]) {
        for sub in discoveredListStack.arrangedSubviews {
            discoveredListStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        if cameras.isEmpty {
            let wrap = UIView()
            let hint = UILabel()
            hint.text = L10n.tr("ble.list.waiting_adv")
            hint.font = .systemFont(ofSize: 13.5, weight: .regular)
            hint.textColor = .secondaryLabel
            hint.textAlignment = .center
            hint.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(hint)
            NSLayoutConstraint.activate([
                hint.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 18),
                hint.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -18),
                hint.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 16),
                hint.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -16)
            ])
            discoveredListStack.addArrangedSubview(wrap)
            return
        }

        let limited = Array(cameras.prefix(6))
        for (idx, cam) in limited.enumerated() {
            let row = UIView()
            let nameLabel = UILabel()
            nameLabel.text = cam.name
            nameLabel.font = .systemFont(ofSize: 15.5, weight: .semibold)
            nameLabel.textColor = .label

            let subLabel = UILabel()
            let pairingTag = cam.isPairingMode ? L10n.tr("ble.list.pairable_tag") : ""
            subLabel.text = "\(pairingTag)\(cam.rssi) dBm"
            subLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            subLabel.textColor = cam.isPairingMode ? .systemGreen : .secondaryLabel

            let textStack = UIStackView(arrangedSubviews: [nameLabel, subLabel])
            textStack.axis = .vertical
            textStack.spacing = 2
            textStack.translatesAutoresizingMaskIntoConstraints = false

            let camID = cam.id
            let pairBtn = LiquidGlass.makeButton(
                title: L10n.tr("ble_guide.action.pair"),
                role: .prominent,
                tint: cam.isPairingMode ? .systemGreen : .systemBlue,
                compact: true
            )
            pairBtn.addAction(UIAction { [weak self] _ in
                self?.onSelectCameraTapped?(camID)
            }, for: .touchUpInside)

            row.addSubview(textStack)
            row.addSubview(pairBtn)
            NSLayoutConstraint.activate([
                textStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 12),
                textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -12),
                textStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                pairBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                pairBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                pairBtn.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 10)
            ])
            discoveredListStack.addArrangedSubview(row)

            if idx < limited.count - 1 {
                let sepWrap = UIView()
                let sep = UIView()
                sep.backgroundColor = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                sepWrap.addSubview(sep)
                NSLayoutConstraint.activate([
                    sep.topAnchor.constraint(equalTo: sepWrap.topAnchor),
                    sep.bottomAnchor.constraint(equalTo: sepWrap.bottomAnchor),
                    sep.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: 16),
                    sep.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor),
                    sep.heightAnchor.constraint(equalToConstant: 0.5)
                ])
                discoveredListStack.addArrangedSubview(sepWrap)
            }
        }
    }

    private func refreshPasswordLabel() {
        guard let pw = currentCredentials?.password else {
            passwordValueLabel.text = "—"
            return
        }
        passwordValueLabel.text = isPasswordRevealed ? pw : String(repeating: "•", count: max(8, pw.count))
        var cfg = togglePasswordButton.configuration ?? .plain()
        cfg.image = UIImage(systemName: isPasswordRevealed ? "eye.slash" : "eye")
        togglePasswordButton.configuration = cfg
    }

    private func copyCurrentPasswordToPasteboard() {
        guard let pw = currentCredentials?.password, !pw.isEmpty else { return }
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: pw]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(120)
            ]
        )
        let haptic = UINotificationFeedbackGenerator()
        haptic.notificationOccurred(.success)
        onShowToast?(L10n.tr("ble.toast.password_copied_short"))
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Button Handlers

    @objc private func didTapPrimary() {
        switch currentState {
        case .awaitingHotspotJoin(_, let isFirst, _):
            if isFirst {
                copyCurrentPasswordToPasteboard()
            } else {
                onProbeHotspotNowTapped?()
            }
            return
        default:
            break
        }

        switch primaryActionKind {
        case .openSettings:
            openSystemSettings()
        case .startScan:
            onStartScanTapped?()
        case .stopScan:
            onStopScanTapped?()
        case .reconnectBLE:
            onReconnectBLETapped?()
        case .connectWiFi, .retryWiFi:
            onConnectWiFiTapped?()
        case .copyPassword:
            copyCurrentPasswordToPasteboard()
        case .cancelWiFi:
            onCancelWiFiTapped?()
        }
    }

    @objc private func didTapSecondaryLeft() {
        performSecondary(secondaryLeftKind)
    }

    @objc private func didTapSecondaryRight() {
        performSecondary(secondaryRightKind)
    }

    private func performSecondary(_ kind: SecondaryAction) {
        switch kind {
        case .openSettings: openSystemSettings()
        case .probeNow: onProbeHotspotNowTapped?()
        case .cancelWiFi: onCancelWiFiTapped?()
        case .copyPassword: copyCurrentPasswordToPasteboard()
        case .rescan: onStartScanTapped?()
        case .switchManual: onSwitchToManualModeTapped?()
        }
    }

    @objc private func didTapTogglePassword() {
        isPasswordRevealed.toggle()
        refreshPasswordLabel()
    }

    @objc private func didTapCopyPassword() {
        copyCurrentPasswordToPasteboard()
    }

    @objc private func didTapHelp() {
        onHelpTapped?()
    }

    private func configureBandPopupMenu(currentBand: LumixLabFrequencyBand) {
        var cfg = bandPopupButton.configuration ?? .plain()
        let label = (currentBand == .band5GHz) ? L10n.tr("ble_guide.band.5g_short") : L10n.tr("ble_guide.band.24g_short")
        var attr = AttributedString(label)
        attr.font = .systemFont(ofSize: 15, weight: .regular)
        cfg.attributedTitle = attr
        bandPopupButton.configuration = cfg

        let actions = LumixLabFrequencyBand.allCases.map { band in
            let title = (band == .band5GHz) ? L10n.tr("ble_guide.band.5g_option") : L10n.tr("ble_guide.band.24g_option")
            return UIAction(
                title: title,
                state: (band == currentBand) ? .on : .off
            ) { [weak self] _ in
                guard band != currentBand else { return }
                self?.onBandChanged?(band)
            }
        }
        bandPopupButton.menu = UIMenu(title: L10n.tr("ble_guide.band.title"), children: actions)
    }
}

// MARK: - Thin 3-Segment Progress Bar

@MainActor
private final class StepProgressBarView: UIView {
    private let segments: [UIView] = (0..<3).map { _ in
        let v = UIView()
        v.layer.cornerRadius = 1.75
        v.backgroundColor = .quaternarySystemFill
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 3.5).isActive = true
        return v
    }

    private let captionLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 12.5, weight: .medium)
        l.textColor = .secondaryLabel
        return l
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let barRow = UIStackView(arrangedSubviews: segments)
        barRow.axis = .horizontal
        barRow.distribution = .fillEqually
        barRow.spacing = 6

        let stack = UIStackView(arrangedSubviews: [barRow, captionLabel])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(activeStep: Int, completedCount: Int, caption: String) {
        captionLabel.text = caption
        UIView.animate(withDuration: 0.22) {
            for (idx, seg) in self.segments.enumerated() {
                let stepNum = idx + 1
                if stepNum <= completedCount {
                    seg.backgroundColor = .systemGreen
                } else if stepNum == activeStep {
                    seg.backgroundColor = .systemBlue
                } else {
                    seg.backgroundColor = .quaternarySystemFill
                }
            }
        }
    }
}

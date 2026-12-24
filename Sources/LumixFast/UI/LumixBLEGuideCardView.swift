import UIKit
import UniformTypeIdentifiers

/// Embedded Liquid Glass step-by-step guidance card for the LUMIX Lab Bluetooth -> Wi-Fi connection workflow.
///
/// Guides users cleanly through:
/// 1. First-time pure-BLE camera pairing (camera menu path + live discovered camera picker).
/// 2. Daily auto-BLE reconnect & 5GHz/2.4GHz band selection.
/// 3. One-tap remote Wi-Fi AP activation via Bluetooth (zero camera menu clicks).
/// 4. Dual-track hotspot join: system popup (paid cert) OR auto-detection + copy password / Control Center guide
///    tailored for free Apple ID sideloading & LiveContainer.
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

    private let cardGlass = GlassView(style: .regular, shape: .rounded(26), interactive: false)

    private let rootStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 12
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    // 3-Step horizontal stepper
    private let stepperStack: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.distribution = .fillEqually
        s.spacing = 6
        return s
    }()
    private let step1Pill = StepPillView(index: 1, title: L10n.tr("ble_guide.step.1"))
    private let step2Pill = StepPillView(index: 2, title: L10n.tr("ble_guide.step.2"))
    private let step3Pill = StepPillView(index: 3, title: L10n.tr("ble_guide.step.3"))

    // Hero header
    private let heroRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.alignment = .center
        s.spacing = 10
        return s
    }()

    private let heroIconView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.tintColor = .systemBlue
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.widthAnchor.constraint(equalToConstant: 32).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return iv
    }()

    private let heroSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        return ai
    }()

    private let heroTitleStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 2
        return s
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 17, weight: .semibold)
        l.textColor = .label
        l.numberOfLines = 2
        return l
    }()

    private let badgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        l.textColor = .secondaryLabel
        l.numberOfLines = 2
        return l
    }()

    // Live auto-detect pulsing banner (shown in awaitingHotspotJoin)
    private let liveBannerContainer: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let liveBannerSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        ai.color = .systemBlue
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let liveBannerLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 12.5, weight: .semibold)
        l.textColor = .systemBlue
        l.numberOfLines = 2
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    // Wi-Fi frequency band row (shown in bleReady)
    private let bandRowContainer: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.45)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let bandTitleLabel: UILabel = {
        let l = UILabel()
        l.text = L10n.tr("ble_guide.band.title")
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let bandPopupButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .systemBlue
        cfg.indicator = .popup
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 4)
        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }()

    // Credentials panel (shown in awaitingHotspotJoin)
    private let credentialsContainer: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.55)
        v.layer.cornerRadius = 14
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let ssidValueLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 14, weight: .bold)
        l.textColor = .label
        return l
    }()

    private let passwordValueLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 14, weight: .semibold)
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
        let b = LiquidGlass.makeButton(
            title: L10n.tr("ble_guide.creds.copy_password"),
            systemImage: "doc.on.doc",
            role: .standard,
            tint: .systemBlue,
            compact: true
        )
        return b
    }()

    // Step-by-step instructions container
    private let guideBox: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.38)
        v.layer.cornerRadius = 14
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let guideHeaderLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 12.5, weight: .semibold)
        l.textColor = .secondaryLabel
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let guideBodyLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .regular)
        l.textColor = .label
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    // Discovered BLE cameras list (during scanning)
    private let discoveredListStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 8
        s.isHidden = true
        return s
    }()

    // Action buttons area
    private let primaryButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("ble_guide.action.scan_nearby"),
            systemImage: "dot.radiowaves.left.and.right",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let secondaryActionRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.distribution = .fillEqually
        s.spacing = 8
        s.isHidden = true
        return s
    }()

    private let secondaryLeftButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("common.open_settings"),
            systemImage: "gear",
            role: .standard,
            tint: .systemBlue,
            compact: false
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        return b
    }()

    private let secondaryRightButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("ble_guide.action.probe_now"),
            systemImage: "arrow.clockwise",
            role: .standard,
            tint: .label,
            compact: false
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        return b
    }()

    private let footerStack: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.distribution = .equalSpacing
        s.alignment = .center
        return s
    }()

    private let switchManualButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .secondaryLabel
        var attr = AttributedString(L10n.tr("ble_guide.footer.switch_manual"))
        attr.font = .systemFont(ofSize: 12, weight: .medium)
        cfg.attributedTitle = attr
        return UIButton(configuration: cfg)
    }()

    private let managePairButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .systemOrange
        var attr = AttributedString(L10n.tr("ble_guide.footer.manage_pair"))
        attr.font = .systemFont(ofSize: 12, weight: .medium)
        cfg.attributedTitle = attr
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
        scrollView.addSubview(cardGlass)
        cardGlass.contentView.addSubview(rootStack)

        stepperStack.addArrangedSubview(step1Pill)
        stepperStack.addArrangedSubview(step2Pill)
        stepperStack.addArrangedSubview(step3Pill)

        heroTitleStack.addArrangedSubview(titleLabel)
        heroTitleStack.addArrangedSubview(badgeLabel)
        heroRow.addArrangedSubview(heroSpinner)
        heroRow.addArrangedSubview(heroIconView)
        heroRow.addArrangedSubview(heroTitleStack)

        liveBannerContainer.addSubview(liveBannerSpinner)
        liveBannerContainer.addSubview(liveBannerLabel)

        bandRowContainer.addSubview(bandTitleLabel)
        bandRowContainer.addSubview(bandPopupButton)

        // Credentials inner stack
        let ssidTitle = makeMiniCaption(L10n.tr("ble_guide.creds.ssid_caption"))
        let passTitle = makeMiniCaption(L10n.tr("ble_guide.creds.password_caption"))
        let passRow = UIStackView(arrangedSubviews: [passwordValueLabel, togglePasswordButton, UIView(), copyPasswordInlineButton])
        passRow.axis = .horizontal
        passRow.alignment = .center
        passRow.spacing = 6
        let credStack = UIStackView(arrangedSubviews: [ssidTitle, ssidValueLabel, passTitle, passRow])
        credStack.axis = .vertical
        credStack.spacing = 4
        credStack.setCustomSpacing(8, after: ssidValueLabel)
        credStack.translatesAutoresizingMaskIntoConstraints = false
        credentialsContainer.addSubview(credStack)

        guideBox.addSubview(guideHeaderLabel)
        guideBox.addSubview(guideBodyLabel)

        secondaryActionRow.addArrangedSubview(secondaryLeftButton)
        secondaryActionRow.addArrangedSubview(secondaryRightButton)

        footerStack.addArrangedSubview(switchManualButton)
        footerStack.addArrangedSubview(managePairButton)

        rootStack.addArrangedSubview(stepperStack)
        rootStack.addArrangedSubview(heroRow)
        rootStack.addArrangedSubview(liveBannerContainer)
        rootStack.addArrangedSubview(bandRowContainer)
        rootStack.addArrangedSubview(credentialsContainer)
        rootStack.addArrangedSubview(discoveredListStack)
        rootStack.addArrangedSubview(guideBox)
        rootStack.addArrangedSubview(primaryButton)
        rootStack.addArrangedSubview(secondaryActionRow)
        rootStack.addArrangedSubview(footerStack)

        LiquidGlass.hideSystemTopEdgeEffect(of: scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            cardGlass.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 6),
            cardGlass.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -10),
            cardGlass.centerXAnchor.constraint(equalTo: scrollView.contentLayoutGuide.centerXAnchor),
            cardGlass.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.contentLayoutGuide.leadingAnchor),
            cardGlass.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.contentLayoutGuide.trailingAnchor),
            cardGlass.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor).withPriority(.defaultHigh),
            cardGlass.widthAnchor.constraint(lessThanOrEqualToConstant: 400),

            rootStack.topAnchor.constraint(equalTo: cardGlass.contentView.topAnchor, constant: 18),
            rootStack.leadingAnchor.constraint(equalTo: cardGlass.contentView.leadingAnchor, constant: 18),
            rootStack.trailingAnchor.constraint(equalTo: cardGlass.contentView.trailingAnchor, constant: -18),
            rootStack.bottomAnchor.constraint(equalTo: cardGlass.contentView.bottomAnchor, constant: -14),

            liveBannerSpinner.leadingAnchor.constraint(equalTo: liveBannerContainer.leadingAnchor, constant: 12),
            liveBannerSpinner.centerYAnchor.constraint(equalTo: liveBannerContainer.centerYAnchor),
            liveBannerLabel.topAnchor.constraint(equalTo: liveBannerContainer.topAnchor, constant: 10),
            liveBannerLabel.bottomAnchor.constraint(equalTo: liveBannerContainer.bottomAnchor, constant: -10),
            liveBannerLabel.leadingAnchor.constraint(equalTo: liveBannerSpinner.trailingAnchor, constant: 8),
            liveBannerLabel.trailingAnchor.constraint(equalTo: liveBannerContainer.trailingAnchor, constant: -12),

            bandTitleLabel.leadingAnchor.constraint(equalTo: bandRowContainer.leadingAnchor, constant: 12),
            bandTitleLabel.centerYAnchor.constraint(equalTo: bandRowContainer.centerYAnchor),
            bandPopupButton.topAnchor.constraint(equalTo: bandRowContainer.topAnchor, constant: 4),
            bandPopupButton.bottomAnchor.constraint(equalTo: bandRowContainer.bottomAnchor, constant: -4),
            bandPopupButton.trailingAnchor.constraint(equalTo: bandRowContainer.trailingAnchor, constant: -8),
            bandPopupButton.leadingAnchor.constraint(greaterThanOrEqualTo: bandTitleLabel.trailingAnchor, constant: 8),

            credStack.topAnchor.constraint(equalTo: credentialsContainer.topAnchor, constant: 12),
            credStack.bottomAnchor.constraint(equalTo: credentialsContainer.bottomAnchor, constant: -12),
            credStack.leadingAnchor.constraint(equalTo: credentialsContainer.leadingAnchor, constant: 12),
            credStack.trailingAnchor.constraint(equalTo: credentialsContainer.trailingAnchor, constant: -12),

            guideHeaderLabel.topAnchor.constraint(equalTo: guideBox.topAnchor, constant: 11),
            guideHeaderLabel.leadingAnchor.constraint(equalTo: guideBox.leadingAnchor, constant: 12),
            guideHeaderLabel.trailingAnchor.constraint(equalTo: guideBox.trailingAnchor, constant: -12),

            guideBodyLabel.topAnchor.constraint(equalTo: guideHeaderLabel.bottomAnchor, constant: 6),
            guideBodyLabel.leadingAnchor.constraint(equalTo: guideBox.leadingAnchor, constant: 12),
            guideBodyLabel.trailingAnchor.constraint(equalTo: guideBox.trailingAnchor, constant: -12),
            guideBodyLabel.bottomAnchor.constraint(equalTo: guideBox.bottomAnchor, constant: -12)
        ])
    }

    private func setupActions() {
        primaryButton.addTarget(self, action: #selector(didTapPrimary), for: .touchUpInside)
        secondaryLeftButton.addTarget(self, action: #selector(didTapSecondaryLeft), for: .touchUpInside)
        secondaryRightButton.addTarget(self, action: #selector(didTapSecondaryRight), for: .touchUpInside)
        togglePasswordButton.addTarget(self, action: #selector(didTapTogglePassword), for: .touchUpInside)
        copyPasswordInlineButton.addTarget(self, action: #selector(didTapCopyPassword), for: .touchUpInside)
        switchManualButton.addTarget(self, action: #selector(didTapSwitchManual), for: .touchUpInside)
        managePairButton.addTarget(self, action: #selector(didTapManagePair), for: .touchUpInside)
    }

    // MARK: - Rendering

    public func render(state: LumixLabWorkflowState) {
        currentState = state

        // Reset optional sections
        heroSpinner.stopAnimating()
        heroSpinner.isHidden = true
        heroIconView.isHidden = false
        liveBannerSpinner.stopAnimating()
        liveBannerContainer.isHidden = true
        bandRowContainer.isHidden = true
        credentialsContainer.isHidden = true
        discoveredListStack.isHidden = true
        secondaryActionRow.isHidden = true
        managePairButton.isHidden = true
        guideBox.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.38)

        let symCfg = UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold)

        switch state {
        case .bluetoothUnavailable(let reason):
            updateStepper(s1: .pending, s2: .pending, s3: .pending)
            heroIconView.image = UIImage(systemName: "exclamationmark.triangle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemOrange
            titleLabel.text = L10n.tr("ble_guide.bt_unavailable.title")
            badgeLabel.text = L10n.tr("ble_guide.bt_unavailable.badge")
            guideHeaderLabel.text = L10n.tr("ble_guide.bt_unavailable.header")
            guideBodyLabel.text = L10n.tr("ble_guide.bt_unavailable.body", reason)
            primaryActionKind = .openSettings
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.open_settings"), systemImage: "gear", role: .prominent, tint: .systemBlue)

        case .unpaired:
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.image = UIImage(systemName: "dot.radiowaves.left.and.right", withConfiguration: symCfg)
            heroIconView.tintColor = .systemBlue
            titleLabel.text = L10n.tr("ble_guide.unpaired.title")
            badgeLabel.text = L10n.tr("ble_guide.unpaired.badge")
            guideHeaderLabel.text = L10n.tr("ble_guide.unpaired.header")
            guideBodyLabel.text = L10n.tr("ble_guide.unpaired.body")
            primaryActionKind = .startScan
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.scan_nearby"), systemImage: "magnifyingglass", role: .prominent, tint: .systemBlue)

        case .scanning(let discovered):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = discovered.isEmpty
                ? L10n.tr("ble_guide.scanning.title_empty")
                : L10n.tr("ble_guide.scanning.title_found", discovered.count)
            badgeLabel.text = discovered.isEmpty
                ? L10n.tr("ble_guide.scanning.badge_empty")
                : L10n.tr("ble_guide.scanning.badge_found")
            rebuildDiscoveredList(discovered)
            discoveredListStack.isHidden = false
            guideHeaderLabel.text = L10n.tr("ble_guide.scanning.header")
            guideBodyLabel.text = L10n.tr("ble_guide.scanning.body")
            primaryActionKind = .stopScan
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.stop_scan"), systemImage: "stop.circle", role: .standard, tint: .label)

        case .bleConnecting(let cameraName, let isFirst):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.connecting.title", cameraName)
            badgeLabel.text = isFirst ? L10n.tr("ble_guide.connecting.badge_first") : L10n.tr("ble_guide.connecting.badge_auto")
            guideHeaderLabel.text = isFirst ? L10n.tr("ble_guide.connecting.header_first") : L10n.tr("ble_guide.connecting.header_auto")
            guideBodyLabel.text = isFirst
                ? L10n.tr("ble_guide.connecting.body_first")
                : L10n.tr("ble_guide.connecting.body_auto")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)
            managePairButton.isHidden = false

        case .bleHandshaking(let cameraName, let isFirst):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = isFirst ? L10n.tr("ble_guide.handshaking.title_first") : L10n.tr("ble_guide.handshaking.title_auto", cameraName)
            badgeLabel.text = L10n.tr("ble_guide.handshaking.badge")
            guideBox.backgroundColor = isFirst
                ? UIColor.systemOrange.withAlphaComponent(0.14)
                : UIColor.secondarySystemFill.withAlphaComponent(0.38)
            guideHeaderLabel.text = isFirst ? L10n.tr("ble_guide.handshaking.header_first") : L10n.tr("ble_guide.handshaking.header_auto")
            guideBodyLabel.text = isFirst
                ? L10n.tr("ble_guide.handshaking.body_first", cameraName)
                : L10n.tr("ble_guide.handshaking.body_auto")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)
            managePairButton.isHidden = false

        case .waitingForPairedCamera(let cameraName):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.waiting.title", cameraName)
            badgeLabel.text = L10n.tr("ble_guide.waiting.badge")
            guideHeaderLabel.text = L10n.tr("ble_guide.waiting.header")
            guideBodyLabel.text = L10n.tr("ble_guide.waiting.body")
            primaryActionKind = .reconnectBLE
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.reconnect_ble"), systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
            managePairButton.isHidden = false

        case .bleReady(let telemetry, let hasOnce):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemGreen
            titleLabel.text = L10n.tr("ble_guide.ready.title", telemetry.displayName)

            var meta: [String] = []
            if let m = telemetry.modelName, !m.isEmpty { meta.append(m) }
            if let fw = telemetry.firmwareVersion, !fw.isEmpty { meta.append("v\(fw)") }
            let slotTags = telemetry.sdCardSlots.filter(\.isInserted).map(\.name)
            if !slotTags.isEmpty { meta.append(slotTags.joined(separator: "+")) }
            badgeLabel.text = meta.isEmpty ? L10n.tr("ble_guide.ready.badge_default") : meta.joined(separator: " · ")

            if let band = telemetry.frequencyBand {
                bandRowContainer.isHidden = false
                configureBandPopupMenu(currentBand: band)
            }

            guideHeaderLabel.text = hasOnce ? L10n.tr("ble_guide.ready.header_returning") : L10n.tr("ble_guide.ready.header_first")
            guideBodyLabel.text = hasOnce
                ? L10n.tr("ble_guide.ready.body_returning")
                : L10n.tr("ble_guide.ready.body_first")
            primaryActionKind = .connectWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.start_wifi"), systemImage: "wifi", role: .prominent, tint: .systemBlue)
            managePairButton.isHidden = false

        case .readingCredentials(let cameraName):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.reading_creds.title")
            badgeLabel.text = L10n.tr("ble_guide.reading_creds.badge", cameraName)
            guideHeaderLabel.text = L10n.tr("ble_guide.reading_creds.header")
            guideBodyLabel.text = L10n.tr("ble_guide.reading_creds.body")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .startingCameraAP(let cameraName, let ssid):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.starting_ap.title")
            badgeLabel.text = L10n.tr("ble_guide.starting_ap.badge", cameraName, ssid)
            guideHeaderLabel.text = L10n.tr("ble_guide.starting_ap.header")
            guideBodyLabel.text = L10n.tr("ble_guide.starting_ap.body")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .joiningHotspotAuto(let ssid):
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.joining_auto.title", ssid)
            badgeLabel.text = L10n.tr("ble_guide.joining_auto.badge")
            guideHeaderLabel.text = L10n.tr("ble_guide.joining_auto.header")
            guideBodyLabel.text = L10n.tr("ble_guide.joining_auto.body", ssid)
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.cancel_and_close_ap"), role: .standard, tint: .secondaryLabel)

        case .awaitingHotspotJoin(let creds, let isFirstTime, _):
            currentCredentials = creds
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.image = UIImage(systemName: "wifi.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemBlue
            titleLabel.text = L10n.tr("ble_guide.awaiting_join.title")
            badgeLabel.text = L10n.tr("ble_guide.awaiting_join.badge")

            liveBannerContainer.isHidden = false
            liveBannerSpinner.startAnimating()
            liveBannerLabel.text = L10n.tr("ble_guide.awaiting_join.live_banner", creds.ssid)

            credentialsContainer.isHidden = false
            ssidValueLabel.text = creds.ssid
            refreshPasswordLabel()

            guideHeaderLabel.text = isFirstTime ? L10n.tr("ble_guide.awaiting_join.header_first") : L10n.tr("ble_guide.awaiting_join.header_returning")
            guideBodyLabel.text = isFirstTime
                ? L10n.tr("ble_guide.awaiting_join.body_first", creds.ssid)
                : L10n.tr("ble_guide.awaiting_join.body_returning", creds.ssid)

            if isFirstTime {
                primaryActionKind = .copyPassword
                LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.copy_password_step1"), systemImage: "doc.on.doc.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("ble_guide.action.open_settings_step2"), systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .probeNow
                LiquidGlass.configure(secondaryRightButton, title: L10n.tr("ble_guide.action.joined_probe_now"), systemImage: "checkmark.circle", role: .standard, tint: .systemGreen)
            } else {
                // Primary CTA triggers immediate hotspot detection (handled in didTapPrimary for awaitingHotspotJoin).
                primaryActionKind = .retryWiFi
                LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.joined_probe_now"), systemImage: "bolt.horizontal.circle.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("common.open_settings"), systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .cancelWiFi
                LiquidGlass.configure(secondaryRightButton, title: L10n.tr("ble_guide.action.close_hotspot"), systemImage: "xmark.circle", role: .standard, tint: .systemRed)
            }
            secondaryActionRow.isHidden = false
            managePairButton.isHidden = false

        case .authenticatingHTTPS(let host, let ssid):
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = L10n.tr("ble_guide.auth_https.title", ssid)
            badgeLabel.text = L10n.tr("ble_guide.auth_https.badge", host)
            guideHeaderLabel.text = L10n.tr("ble_guide.auth_https.header")
            guideBodyLabel.text = L10n.tr("ble_guide.auth_https.body")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("common.cancel"), role: .standard, tint: .secondaryLabel)

        case .connected(let status):
            updateStepper(s1: .done, s2: .done, s3: .done)
            heroIconView.image = UIImage(systemName: "checkmark.seal.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemGreen
            titleLabel.text = L10n.tr("ble_guide.connected.title", status.friendlyName)
            badgeLabel.text = status.endpointDescription
            guideHeaderLabel.text = L10n.tr("ble_guide.connected.header")
            guideBodyLabel.text = L10n.tr("ble_guide.connected.body")
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: L10n.tr("ble_guide.action.disconnect_and_close_ap"), role: .standard, tint: .label)

        case .failed(let message, let hint, let canRetryWiFi):
            updateStepper(s1: .done, s2: .pending, s3: .pending)
            heroIconView.image = UIImage(systemName: "exclamationmark.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemRed
            titleLabel.text = L10n.tr("ble_guide.failed.title")
            badgeLabel.text = message
            guideBox.backgroundColor = UIColor.systemRed.withAlphaComponent(0.10)
            guideHeaderLabel.text = L10n.tr("ble_guide.failed.header")
            guideBodyLabel.text = hint ?? L10n.tr("ble_guide.failed.default_hint")
            primaryActionKind = canRetryWiFi ? .retryWiFi : .reconnectBLE
            LiquidGlass.configure(
                primaryButton,
                title: canRetryWiFi ? L10n.tr("ble_guide.action.retry_ble_wifi") : L10n.tr("ble_guide.action.reconnect_short"),
                systemImage: "arrow.clockwise",
                role: .prominent,
                tint: .systemBlue
            )
            secondaryLeftKind = .rescan
            LiquidGlass.configure(secondaryLeftButton, title: L10n.tr("ble_guide.action.rescan_pair"), systemImage: "magnifyingglass", role: .standard, tint: .systemBlue)
            secondaryRightKind = .openSettings
            LiquidGlass.configure(secondaryRightButton, title: L10n.tr("common.system_settings"), systemImage: "gear", role: .standard, tint: .label)
            secondaryActionRow.isHidden = false
            managePairButton.isHidden = false
        }
    }

    private func updateStepper(s1: StepPillView.State, s2: StepPillView.State, s3: StepPillView.State) {
        step1Pill.setState(s1)
        step2Pill.setState(s2)
        step3Pill.setState(s3)
    }

    private func rebuildDiscoveredList(_ cameras: [LumixLabDiscoveredCamera]) {
        for sub in discoveredListStack.arrangedSubviews {
            discoveredListStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        if cameras.isEmpty {
            let hint = UILabel()
            hint.text = L10n.tr("ble_guide.scanning.list_empty")
            hint.font = .systemFont(ofSize: 12.5, weight: .medium)
            hint.textColor = .secondaryLabel
            hint.textAlignment = .center
            hint.numberOfLines = 0
            discoveredListStack.addArrangedSubview(hint)
            return
        }

        for cam in cameras.prefix(6) {
            let row = UIView()
            row.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.55)
            row.layer.cornerRadius = 12
            row.layer.cornerCurve = .continuous

            let nameLabel = UILabel()
            nameLabel.text = cam.name
            nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
            nameLabel.textColor = .label

            let subLabel = UILabel()
            let pairingTag = cam.isPairingMode ? L10n.tr("ble_guide.scanning.pairing_tag") : ""
            subLabel.text = L10n.tr("ble_guide.scanning.signal", pairingTag, cam.rssi)
            subLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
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
                textStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
                textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
                textStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                pairBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                pairBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
                pairBtn.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 8)
            ])
            discoveredListStack.addArrangedSubview(row)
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

    private func makeMiniCaption(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 11.5, weight: .medium)
        l.textColor = .secondaryLabel
        return l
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
        onShowToast?(L10n.tr("ble_guide.creds.password_copied"))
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
        switch secondaryLeftKind {
        case .openSettings: openSystemSettings()
        case .probeNow: onProbeHotspotNowTapped?()
        case .cancelWiFi: onCancelWiFiTapped?()
        case .copyPassword: copyCurrentPasswordToPasteboard()
        case .rescan: onStartScanTapped?()
        }
    }

    @objc private func didTapSecondaryRight() {
        switch secondaryRightKind {
        case .openSettings: openSystemSettings()
        case .probeNow: onProbeHotspotNowTapped?()
        case .cancelWiFi: onCancelWiFiTapped?()
        case .copyPassword: copyCurrentPasswordToPasteboard()
        case .rescan: onStartScanTapped?()
        }
    }

    @objc private func didTapTogglePassword() {
        isPasswordRevealed.toggle()
        refreshPasswordLabel()
    }

    @objc private func didTapCopyPassword() {
        copyCurrentPasswordToPasteboard()
    }

    private func configureBandPopupMenu(currentBand: LumixLabFrequencyBand) {
        var cfg = bandPopupButton.configuration ?? .plain()
        let label = (currentBand == .band5GHz) ? L10n.tr("ble_guide.band.5g_short") : L10n.tr("ble_guide.band.24g_short")
        var attr = AttributedString(label)
        attr.font = .systemFont(ofSize: 13.5, weight: .semibold)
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

    @objc private func didTapSwitchManual() {
        onSwitchToManualModeTapped?()
    }

    @objc private func didTapManagePair() {
        onUnpairTapped?()
    }
}

// MARK: - Step Pill Subview

@MainActor
private final class StepPillView: UIView {
    enum State {
        case pending
        case active
        case done
    }

    private let index: Int
    private let title: String
    private let label: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 11.5, weight: .semibold)
        l.textAlignment = .center
        l.adjustsFontSizeToFitWidth = true
        l.minimumScaleFactor = 0.8
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    init(index: Int, title: String) {
        self.index = index
        self.title = title
        super.init(frame: .zero)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        ])
        setState(.pending)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setState(_ state: State) {
        switch state {
        case .pending:
            backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.35)
            label.textColor = .secondaryLabel
            label.text = "\(index). \(title)"
        case .active:
            backgroundColor = UIColor.systemBlue.withAlphaComponent(0.16)
            label.textColor = .systemBlue
            label.text = "\(index). \(title)"
        case .done:
            backgroundColor = UIColor.systemGreen.withAlphaComponent(0.16)
            label.textColor = .systemGreen
            label.text = "✓ \(title)"
        }
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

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
    private let step1Pill = StepPillView(index: 1, title: "蓝牙连接")
    private let step2Pill = StepPillView(index: 2, title: "开启热点")
    private let step3Pill = StepPillView(index: 3, title: "连网传图")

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
        l.text = "机内 Wi-Fi 频段"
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
            title: "复制密码",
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
            title: "扫描附近 LUMIX 相机",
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
            title: "打开系统设置",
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
            title: "立即检测",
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
        var attr = AttributedString("老机型 / 手动连热点？切手动模式")
        attr.font = .systemFont(ofSize: 12, weight: .medium)
        cfg.attributedTitle = attr
        return UIButton(configuration: cfg)
    }()

    private let managePairButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .systemOrange
        var attr = AttributedString("重配/解绑")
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
        let ssidTitle = makeMiniCaption("相机热点 (SSID)")
        let passTitle = makeMiniCaption("Wi-Fi 密码（蓝牙已自动解密）")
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
            titleLabel.text = "需要开启蓝牙权限"
            badgeLabel.text = "LUMIX Lab 蓝牙快连依赖 CoreBluetooth"
            guideHeaderLabel.text = "开启步骤（LiveContainer / 侧载适用）"
            guideBodyLabel.text = """
            1. 确认 iPhone 系统蓝牙已开启
            2. 如在 LiveContainer 中运行，请前往「设置 → LiveContainer → 蓝牙」确认已允许
            3. \(reason)
            """
            primaryActionKind = .openSettings
            LiquidGlass.configure(primaryButton, title: "打开系统设置", systemImage: "gear", role: .prominent, tint: .systemBlue)

        case .unpaired:
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.image = UIImage(systemName: "dot.radiowaves.left.and.right", withConfiguration: symCfg)
            heroIconView.tintColor = .systemBlue
            titleLabel.text = "蓝牙自动开 Wi-Fi（首次配对）"
            badgeLabel.text = "支持 S5M2 / S5M2X / S9 / G9II / GH7 / S1II 系列"
            guideHeaderLabel.text = "首次配对步骤（配对一次，以后开机自动连）"
            guideBodyLabel.text = """
            1. 打开相机电源，先划掉后台官方 LUMIX Lab（避免抢占蓝牙）
            2. 相机菜单：设置(扳手) → 蓝牙 → 蓝牙功能 → 配对 → 添加新设备
            3. 点击下方扫描并选中你的相机，在机身屏幕点击「是」完成绑定
            """
            primaryActionKind = .startScan
            LiquidGlass.configure(primaryButton, title: "扫描附近 LUMIX 相机", systemImage: "magnifyingglass", role: .prominent, tint: .systemBlue)

        case .scanning(let discovered):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = discovered.isEmpty ? "正在扫描附近 LUMIX 相机..." : "发现 \(discovered.count) 台 LUMIX 相机"
            badgeLabel.text = discovered.isEmpty ? "请确认相机已进入「蓝牙 → 配对」界面" : "点击下方相机即可开始纯蓝牙配对"
            rebuildDiscoveredList(discovered)
            discoveredListStack.isHidden = false
            guideHeaderLabel.text = "找不到相机？检查这 2 点"
            guideBodyLabel.text = """
            • 相机菜单：设置(扳手) → 蓝牙 → 蓝牙功能 → 配对（屏幕应显示等待配对）
            • 确认官方 LUMIX Lab / LUMIX Sync 已从后台划掉，否则相机会被占用
            """
            primaryActionKind = .stopScan
            LiquidGlass.configure(primaryButton, title: "停止扫描", systemImage: "stop.circle", role: .standard, tint: .label)

        case .bleConnecting(let cameraName, let isFirst):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "正在连接蓝牙 · \(cameraName)"
            badgeLabel.text = isFirst ? "正在建立首次配对通道..." : "正在自动重连已绑定相机..."
            guideHeaderLabel.text = isFirst ? "请留意相机屏幕" : "正在自动握手"
            guideBodyLabel.text = isFirst
                ? "连接后相机将弹出配对确认，请在相机屏幕点击「是」。"
                : "无需操作相机菜单，蓝牙连接成功后即可一键开启机内 Wi-Fi。"
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消", role: .standard, tint: .secondaryLabel)
            managePairButton.isHidden = false

        case .bleHandshaking(let cameraName, let isFirst):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = isFirst ? "请在相机屏幕点击「是」确认" : "正在蓝牙握手 · \(cameraName)"
            badgeLabel.text = "正在验证身份（LUMIX Lab 协议）"
            guideBox.backgroundColor = isFirst
                ? UIColor.systemOrange.withAlphaComponent(0.14)
                : UIColor.secondarySystemFill.withAlphaComponent(0.38)
            guideHeaderLabel.text = isFirst ? "需要机身确认" : "正在同步机身状态"
            guideBodyLabel.text = isFirst
                ? "请在 \(cameraName) 屏幕上点击「是」允许 LumixFast 配对。确认后以后打开 App 就会自动连上蓝牙。"
                : "正在读取相机型号、存储卡槽与 5GHz Wi-Fi 频段状态..."
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消", role: .standard, tint: .secondaryLabel)
            managePairButton.isHidden = false

        case .waitingForPairedCamera(let cameraName):
            updateStepper(s1: .active, s2: .pending, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "等待 \(cameraName) 蓝牙上线..."
            badgeLabel.text = "已绑定 · 开机后将自动连接（无需进相机菜单）"
            guideHeaderLabel.text = "操作提示"
            guideBodyLabel.text = """
            1. 直接拨开相机电源开关（无需进入相机蓝牙/Wi-Fi 菜单）
            2. 若超过 10 秒未连上，请先划掉后台官方 LUMIX Lab 后点下方重试
            3. 如在相机里删过配对记录，点右下角「重配/解绑」重新配对即可
            """
            primaryActionKind = .reconnectBLE
            LiquidGlass.configure(primaryButton, title: "立即重连蓝牙", systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
            managePairButton.isHidden = false

        case .bleReady(let telemetry, let hasOnce):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemGreen
            titleLabel.text = "蓝牙已就绪 · \(telemetry.displayName)"

            var meta: [String] = []
            if let m = telemetry.modelName, !m.isEmpty { meta.append(m) }
            if let fw = telemetry.firmwareVersion, !fw.isEmpty { meta.append("v\(fw)") }
            let slotTags = telemetry.sdCardSlots.filter(\.isInserted).map(\.name)
            if !slotTags.isEmpty { meta.append(slotTags.joined(separator: "+")) }
            badgeLabel.text = meta.isEmpty ? "已通过蓝牙连接相机，随时可开启机内 Wi-Fi" : meta.joined(separator: " · ")

            if let band = telemetry.frequencyBand {
                bandRowContainer.isHidden = false
                configureBandPopupMenu(currentBand: band)
            }

            guideHeaderLabel.text = hasOnce ? "下一步（免碰相机，一键开热点）" : "下一步（首次连热点步骤）"
            guideBodyLabel.text = hasOnce
                ? """
                1. 点击下方按钮，蓝牙将自动打开相机 5GHz Wi-Fi（无需点相机菜单）
                2. 户外无其他 Wi-Fi：原地等 3–6 秒，iOS 自动加入热点后直接进相册
                3. 室内连着家用 Wi-Fi：下拉控制中心 → 长按 Wi-Fi → 点相机热点（免输密码）
                """
                : """
                1. 点击下方按钮，蓝牙自动打开相机热点并解密 Wi-Fi 密码
                2. 首次需在系统 Wi-Fi 粘贴一次密码（保持「自动加入」开启）
                3. 以后 iOS 会永久记住密码，日常传图不用再输密码、也不用进相机菜单
                """
            primaryActionKind = .connectWiFi
            LiquidGlass.configure(primaryButton, title: "蓝牙开启 Wi-Fi 并传图", systemImage: "wifi", role: .prominent, tint: .systemBlue)
            managePairButton.isHidden = false

        case .readingCredentials(let cameraName):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "正在读取相机 Wi-Fi 凭据..."
            badgeLabel.text = "\(cameraName) · 蓝牙安全读取 SSID、密码与证书指纹"
            guideHeaderLabel.text = "全自动执行中"
            guideBodyLabel.text = "无需操作相机，正在通过蓝牙读取机内热点信息..."
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消", role: .standard, tint: .secondaryLabel)

        case .startingCameraAP(let cameraName, let ssid):
            updateStepper(s1: .done, s2: .active, s3: .pending)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "正在蓝牙开启相机 Wi-Fi..."
            badgeLabel.text = "\(cameraName) → 热点 \(ssid)"
            guideHeaderLabel.text = "远程唤醒机内热点（约 2–5 秒）"
            guideBodyLabel.text = "已向相机发送蓝牙指令（ACTION_MODE），请保持相机处于拍摄待机界面，无需手动进入菜单。"
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消", role: .standard, tint: .secondaryLabel)

        case .joiningHotspotAuto(let ssid):
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "正在加入相机热点 \(ssid)..."
            badgeLabel.text = "相机 Wi-Fi 已由蓝牙开启"
            guideHeaderLabel.text = "如弹出系统确认框"
            guideBodyLabel.text = "如系统弹出“想要加入 Wi-Fi 网络 \(ssid)”，请点击「加入」；若为免费侧载 / LiveContainer，将自动切换为下方引导并实时侦测入网。"
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消并关闭热点", role: .standard, tint: .secondaryLabel)

        case .awaitingHotspotJoin(let creds, let isFirstTime, _):
            currentCredentials = creds
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.image = UIImage(systemName: "wifi.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemBlue
            titleLabel.text = "相机 Wi-Fi 已开启，等待手机连入"
            badgeLabel.text = "相机端已完成 · 无需操作机身菜单"

            liveBannerContainer.isHidden = false
            liveBannerSpinner.startAnimating()
            liveBannerLabel.text = "正在自动侦测热点 \(creds.ssid) 连通，连上后将自动鉴权并进入相册..."

            credentialsContainer.isHidden = false
            ssidValueLabel.text = creds.ssid
            refreshPasswordLabel()

            guideHeaderLabel.text = isFirstTime ? "首次连接引导（只需粘贴 1 次密码）" : "极速连入指引（已记住密码，免输）"
            guideBodyLabel.text = isFirstTime
                ? """
                1. 点击下方「复制密码」，再点「打开系统设置」→ 无线局域网
                2. 选择热点 \(creds.ssid) 并粘贴密码连接（保持「自动加入」开启）
                3. 切回 LumixFast，App 会自动识别并立刻进入相册（以后无需再输密码）
                """
                : """
                • 户外无其他 Wi-Fi：原地稍等 3–6 秒，iOS 会自动连上并直接进相册
                • 室内连着家用 Wi-Fi：从屏幕右上角下拉控制中心 → 长按 Wi-Fi 图标 → 点一下 \(creds.ssid)（免密码），收起控制中心即刻进入相册
                • 如遇卡住，请先关闭 VPN / LocalDevVPN 代理
                """

            if isFirstTime {
                primaryActionKind = .copyPassword
                LiquidGlass.configure(primaryButton, title: "1. 复制密码（2 分钟自动清空）", systemImage: "doc.on.doc.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: "2. 打开系统设置", systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .probeNow
                LiquidGlass.configure(secondaryRightButton, title: "我已连上，立即检测", systemImage: "checkmark.circle", role: .standard, tint: .systemGreen)
            } else {
                // Primary CTA triggers immediate hotspot detection (handled in didTapPrimary for awaitingHotspotJoin).
                primaryActionKind = .retryWiFi
                LiquidGlass.configure(primaryButton, title: "我已连上，立即检测", systemImage: "bolt.horizontal.circle.fill", role: .prominent, tint: .systemBlue)
                secondaryLeftKind = .openSettings
                LiquidGlass.configure(secondaryLeftButton, title: "打开系统设置", systemImage: "gear", role: .standard, tint: .systemBlue)
                secondaryRightKind = .cancelWiFi
                LiquidGlass.configure(secondaryRightButton, title: "关闭相机热点", systemImage: "xmark.circle", role: .standard, tint: .systemRed)
            }
            secondaryActionRow.isHidden = false
            managePairButton.isHidden = false

        case .authenticatingHTTPS(let host, let ssid):
            updateStepper(s1: .done, s2: .done, s3: .active)
            heroIconView.isHidden = true
            heroSpinner.isHidden = false
            heroSpinner.startAnimating()
            titleLabel.text = "已连上 \(ssid)，正在安全鉴权..."
            badgeLabel.text = "HTTPS \(host):443 · TLS 证书指纹校验"
            guideHeaderLabel.text = "即将进入相册"
            guideBodyLabel.text = "正在通过蓝牙证书指纹校验加密链路并登录相机相册（首次冷启动可能需要 3–5 秒）..."
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "取消", role: .standard, tint: .secondaryLabel)

        case .connected(let status):
            updateStepper(s1: .done, s2: .done, s3: .done)
            heroIconView.image = UIImage(systemName: "checkmark.seal.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemGreen
            titleLabel.text = "已连接 · \(status.friendlyName)"
            badgeLabel.text = status.endpointDescription
            guideHeaderLabel.text = "连接就绪"
            guideBodyLabel.text = "正在加载相机照片目录..."
            primaryActionKind = .cancelWiFi
            LiquidGlass.configure(primaryButton, title: "断开并关闭热点", role: .standard, tint: .label)

        case .failed(let message, let hint, let canRetryWiFi):
            updateStepper(s1: .done, s2: .pending, s3: .pending)
            heroIconView.image = UIImage(systemName: "exclamationmark.circle.fill", withConfiguration: symCfg)
            heroIconView.tintColor = .systemRed
            titleLabel.text = "连接未完成"
            badgeLabel.text = message
            guideBox.backgroundColor = UIColor.systemRed.withAlphaComponent(0.10)
            guideHeaderLabel.text = "排查建议"
            guideBodyLabel.text = hint ?? "请确认相机未停留在菜单中，且手机未开启 VPN / 全局代理，然后重试。"
            primaryActionKind = canRetryWiFi ? .retryWiFi : .reconnectBLE
            LiquidGlass.configure(primaryButton, title: canRetryWiFi ? "重新通过蓝牙开启 Wi-Fi" : "重连蓝牙", systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
            secondaryLeftKind = .rescan
            LiquidGlass.configure(secondaryLeftButton, title: "重新扫描配对", systemImage: "magnifyingglass", role: .standard, tint: .systemBlue)
            secondaryRightKind = .openSettings
            LiquidGlass.configure(secondaryRightButton, title: "系统设置", systemImage: "gear", role: .standard, tint: .label)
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
            hint.text = "尚未发现 LUMIX 广播，请靠近相机并打开相机「蓝牙 → 配对」..."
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
            let pairingTag = cam.isPairingMode ? "待配对 · " : ""
            subLabel.text = "\(pairingTag)信号 \(cam.rssi) dBm"
            subLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            subLabel.textColor = cam.isPairingMode ? .systemGreen : .secondaryLabel

            let textStack = UIStackView(arrangedSubviews: [nameLabel, subLabel])
            textStack.axis = .vertical
            textStack.spacing = 2
            textStack.translatesAutoresizingMaskIntoConstraints = false

            let camID = cam.id
            let pairBtn = LiquidGlass.makeButton(
                title: "配对",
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
        onShowToast?("已复制热点密码（仅本机有效，2 分钟后自动清空）")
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
        let label = (currentBand == .band5GHz) ? "5GHz (推荐)" : "2.4GHz"
        var attr = AttributedString(label)
        attr.font = .systemFont(ofSize: 13.5, weight: .semibold)
        cfg.attributedTitle = attr
        bandPopupButton.configuration = cfg

        let actions = LumixLabFrequencyBand.allCases.map { band in
            let title = (band == .band5GHz) ? "5GHz（高速推荐）" : "2.4GHz（兼容性优先）"
            return UIAction(
                title: title,
                state: (band == currentBand) ? .on : .off
            ) { [weak self] _ in
                guard band != currentBand else { return }
                self?.onBandChanged?(band)
            }
        }
        bandPopupButton.menu = UIMenu(title: "机内 Wi-Fi 频段", children: actions)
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

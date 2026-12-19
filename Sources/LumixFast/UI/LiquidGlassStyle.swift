import UIKit

/// Native iOS 26+ Liquid Glass (`UIGlassEffect`) bridge & cohesive UIKit optical design system.
/// - On iPhone running iOS 26+ (e.g. iPhone 17 Pro Max), dynamically instantiates Apple's genuine
///   `UIGlassEffect` (`.regular` / `.clear`, `interactive`, `tintColor`) via safe Obj-C runtime dispatch,
///   so the exact same source compiles cleanly under BOTH iOS 18 SDK (GitHub Actions) AND iOS 26/27 SDK (WSL2).
/// - On iOS 17-18, seamlessly renders multi-layered translucent materials with directional specular rim refraction.
@MainActor
public enum LiquidGlassFactory {
    public enum Tone {
        case regular
        case clear
        case darkClear
        case tinted(UIColor)
    }

    public static let supportsNativeLiquidGlass: Bool = {
        NSClassFromString("UIGlassEffect") != nil
    }()

    public static func makeVisualEffect(tone: Tone = .regular, interactive: Bool = false) -> UIVisualEffect {
        if let glassClass = NSClassFromString("UIGlassEffect") as? NSObject.Type {
            let sel = NSSelectorFromString("effectWithStyle:")
            if glassClass.responds(to: sel) {
                typealias FactoryIMP = @convention(c) (AnyObject, Selector, Int) -> Unmanaged<UIVisualEffect>?
                let imp = unsafeBitCast(glassClass.method(for: sel), to: FactoryIMP.self)
                let styleRaw: Int
                switch tone {
                case .clear, .darkClear:
                    styleRaw = 1 // UIGlassEffectStyleClear
                case .regular, .tinted:
                    styleRaw = 0 // UIGlassEffectStyleRegular
                }
                if let effect = imp(glassClass, sel, styleRaw)?.takeUnretainedValue() {
                    if interactive, effect.responds(to: NSSelectorFromString("setInteractive:")) {
                        effect.setValue(true, forKey: "interactive")
                    }
                    switch tone {
                    case .tinted(let color):
                        if effect.responds(to: NSSelectorFromString("setTintColor:")) {
                            effect.setValue(color, forKey: "tintColor")
                        }
                    case .darkClear:
                        if effect.responds(to: NSSelectorFromString("setTintColor:")) {
                            effect.setValue(UIColor.black.withAlphaComponent(0.32), forKey: "tintColor")
                        }
                    case .regular, .clear:
                        break
                    }
                    return effect
                }
            }
        }

        switch tone {
        case .clear, .darkClear:
            return UIBlurEffect(style: .systemUltraThinMaterialDark)
        case .regular, .tinted:
            return UIBlurEffect(style: .systemUltraThinMaterial)
        }
    }

    /// Configures a navigation bar to float transparently over full-bleed content,
    /// letting iOS 26 render native Liquid Glass bar button capsules automatically.
    public static func configureTransparentNavigationBar(_ navBar: UINavigationBar?) {
        guard let navBar else { return }
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.titleTextAttributes = [
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
            .foregroundColor: UIColor.label
        ]
        navBar.standardAppearance = appearance
        navBar.scrollEdgeAppearance = appearance
        navBar.compactAppearance = appearance
        navBar.isTranslucent = true
    }

    public static func styleSegmentedControl(_ sc: UISegmentedControl, compact: Bool = false) {
        sc.backgroundColor = .clear
        let fontSize: CGFloat = compact ? 11.5 : 12.5
        sc.setTitleTextAttributes(
            [.font: UIFont.systemFont(ofSize: fontSize, weight: .medium)],
            for: .normal
        )
        sc.setTitleTextAttributes(
            [.font: UIFont.systemFont(ofSize: fontSize, weight: .semibold)],
            for: .selected
        )
    }

    /// Creates a crisp capsule button matching Liquid Glass aesthetics (with smooth spring press feedback).
    public static func makeGlassActionButton(
        title: String,
        systemImage: String? = nil,
        prominent: Bool = false,
        accentColor: UIColor = .systemBlue,
        mini: Bool = false
    ) -> LiquidGlassInteractiveButton {
        let btn = LiquidGlassInteractiveButton(
            prominent: prominent,
            accentColor: accentColor,
            mini: mini
        )
        btn.applyTitle(title, systemImage: systemImage)
        return btn
    }
}

/// Reusable floating Liquid Glass surface with continuous superellipse geometry,
/// genuine iOS 26 `UIGlassEffect` refraction (or specular rim glass fallback on iOS 17-18),
/// and soft floating ambient depth shadow.
@MainActor
public final class LiquidGlassView: UIView {
    public let effectView: UIVisualEffectView
    public var contentView: UIView { effectView.contentView }

    public var isCapsule: Bool = false {
        didSet { setNeedsLayout() }
    }

    public var cornerRadiusValue: CGFloat = 20 {
        didSet { setNeedsLayout() }
    }

    private let tone: LiquidGlassFactory.Tone
    private let fallbackTintOverlay = UIView()
    private let rimGradientLayer = CAGradientLayer()
    private let rimMaskLayer = CAShapeLayer()
    private var showsSpecularRim: Bool

    public init(
        tone: LiquidGlassFactory.Tone = .regular,
        cornerRadius: CGFloat = 20,
        isCapsule: Bool = false,
        interactive: Bool = false
    ) {
        self.tone = tone
        self.cornerRadiusValue = cornerRadius
        self.isCapsule = isCapsule
        self.showsSpecularRim = !LiquidGlassFactory.supportsNativeLiquidGlass
        self.effectView = UIVisualEffectView(
            effect: LiquidGlassFactory.makeVisualEffect(tone: tone, interactive: interactive)
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupSurface()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSurface() {
        backgroundColor = .clear
        clipsToBounds = false

        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.clipsToBounds = true
        effectView.layer.cornerCurve = .continuous
        addSubview(effectView)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        if showsSpecularRim {
            fallbackTintOverlay.isUserInteractionEnabled = false
            fallbackTintOverlay.translatesAutoresizingMaskIntoConstraints = false
            effectView.contentView.insertSubview(fallbackTintOverlay, at: 0)
            NSLayoutConstraint.activate([
                fallbackTintOverlay.topAnchor.constraint(equalTo: effectView.contentView.topAnchor),
                fallbackTintOverlay.leadingAnchor.constraint(equalTo: effectView.contentView.leadingAnchor),
                fallbackTintOverlay.trailingAnchor.constraint(equalTo: effectView.contentView.trailingAnchor),
                fallbackTintOverlay.bottomAnchor.constraint(equalTo: effectView.contentView.bottomAnchor)
            ])

            rimGradientLayer.startPoint = CGPoint(x: 0.08, y: 0.0)
            rimGradientLayer.endPoint = CGPoint(x: 0.92, y: 1.0)
            rimMaskLayer.fillColor = UIColor.clear.cgColor
            rimMaskLayer.strokeColor = UIColor.white.cgColor
            rimMaskLayer.lineWidth = 1.15
            rimGradientLayer.mask = rimMaskLayer
            effectView.layer.addSublayer(rimGradientLayer)
        }

        // Soft floating elevation shadow (lightweight & clean even under native UIGlassEffect)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 6)
        layer.shadowRadius = LiquidGlassFactory.supportsNativeLiquidGlass ? 12 : 16
        layer.shadowOpacity = LiquidGlassFactory.supportsNativeLiquidGlass ? 0.10 : 0.14

        updateOpticsForCurrentTraits()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: LiquidGlassView, _) in
            self.updateOpticsForCurrentTraits()
        }
    }

    public func updateTone(_ newTone: LiquidGlassFactory.Tone, interactive: Bool = false) {
        effectView.effect = LiquidGlassFactory.makeVisualEffect(tone: newTone, interactive: interactive)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let radius = isCapsule ? (bounds.height * 0.5) : cornerRadiusValue
        effectView.layer.cornerRadius = radius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath

        if showsSpecularRim {
            rimGradientLayer.frame = effectView.bounds
            let insetRect = effectView.bounds.insetBy(dx: 0.6, dy: 0.6)
            rimMaskLayer.path = UIBezierPath(
                roundedRect: insetRect,
                cornerRadius: max(0, radius - 0.6)
            ).cgPath
        }
    }

    private func updateOpticsForCurrentTraits() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        layer.shadowOpacity = isDark
            ? (LiquidGlassFactory.supportsNativeLiquidGlass ? 0.24 : 0.34)
            : (LiquidGlassFactory.supportsNativeLiquidGlass ? 0.08 : 0.12)

        guard showsSpecularRim else { return }
        switch tone {
        case .tinted(let color):
            fallbackTintOverlay.backgroundColor = color.withAlphaComponent(isDark ? 0.28 : 0.18)
        case .darkClear:
            fallbackTintOverlay.backgroundColor = UIColor(white: 0.05, alpha: 0.42)
        case .clear:
            fallbackTintOverlay.backgroundColor = UIColor.white.withAlphaComponent(isDark ? 0.06 : 0.14)
        case .regular:
            fallbackTintOverlay.backgroundColor = isDark
                ? UIColor.white.withAlphaComponent(0.05)
                : UIColor.white.withAlphaComponent(0.32)
        }

        if isDark {
            rimGradientLayer.colors = [
                UIColor.white.withAlphaComponent(0.42).cgColor,
                UIColor.white.withAlphaComponent(0.10).cgColor,
                UIColor.white.withAlphaComponent(0.22).cgColor
            ]
        } else {
            rimGradientLayer.colors = [
                UIColor.white.withAlphaComponent(0.88).cgColor,
                UIColor.white.withAlphaComponent(0.28).cgColor,
                UIColor.white.withAlphaComponent(0.55).cgColor
            ]
        }
    }
}

/// Interactive capsule button with Liquid Glass sheen and tactile spring compression.
@MainActor
public final class LiquidGlassInteractiveButton: UIButton {
    private let glassBackdrop: LiquidGlassView
    private var prominent: Bool
    private var accentColor: UIColor
    private let isMini: Bool

    public init(prominent: Bool = false, accentColor: UIColor = .systemBlue, mini: Bool = false) {
        self.prominent = prominent
        self.accentColor = accentColor
        self.isMini = mini
        let tone: LiquidGlassFactory.Tone = prominent ? .tinted(accentColor) : .regular
        self.glassBackdrop = LiquidGlassView(tone: tone, cornerRadius: 16, isCapsule: true, interactive: true)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupButton()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupButton() {
        glassBackdrop.isUserInteractionEnabled = false
        insertSubview(glassBackdrop, at: 0)
        NSLayoutConstraint.activate([
            glassBackdrop.topAnchor.constraint(equalTo: topAnchor),
            glassBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        var cfg = UIButton.Configuration.plain()
        cfg.cornerStyle = .capsule
        cfg.contentInsets = isMini
            ? NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
            : NSDirectionalEdgeInsets(top: 8, leading: 15, bottom: 8, trailing: 15)
        cfg.imagePadding = 5
        configuration = cfg
        applyTintVisuals()

        addTarget(self, action: #selector(handleTouchDown), for: [.touchDown, .touchDragEnter])
        addTarget(self, action: #selector(handleTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    public func applyTitle(_ title: String, systemImage: String? = nil) {
        var cfg = configuration ?? .plain()
        var attr = AttributedString(title)
        attr.font = UIFont.systemFont(ofSize: isMini ? 12 : 13.5, weight: prominent ? .semibold : .medium)
        cfg.attributedTitle = attr
        if let systemImage {
            let symCfg = UIImage.SymbolConfiguration(pointSize: isMini ? 11.5 : 13.5, weight: .semibold)
            cfg.image = UIImage(systemName: systemImage, withConfiguration: symCfg)
        } else {
            cfg.image = nil
        }
        configuration = cfg
        applyTintVisuals()
    }

    public func setAccent(color: UIColor, prominent: Bool) {
        self.accentColor = color
        self.prominent = prominent
        glassBackdrop.updateTone(prominent ? .tinted(color) : .regular, interactive: true)
        applyTintVisuals()
    }

    private func applyTintVisuals() {
        var cfg = configuration ?? .plain()
        if prominent {
            cfg.baseForegroundColor = LiquidGlassFactory.supportsNativeLiquidGlass ? .white : .white
            if !LiquidGlassFactory.supportsNativeLiquidGlass {
                cfg.background.backgroundColor = accentColor.withAlphaComponent(0.84)
                cfg.background.cornerRadius = 999
            } else {
                cfg.background.backgroundColor = .clear
            }
        } else {
            cfg.baseForegroundColor = accentColor
            cfg.background.backgroundColor = .clear
        }
        configuration = cfg
    }

    public override var isEnabled: Bool {
        didSet {
            alpha = isEnabled ? 1.0 : 0.45
        }
    }

    @objc private func handleTouchDown() {
        UIView.animate(withDuration: 0.14, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.5) {
            self.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }
    }

    @objc private func handleTouchUp() {
        UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.68, initialSpringVelocity: 0.4) {
            self.transform = .identity
        }
    }
}

/// Soft luminous ambient backdrop behind the gallery & floating glass panels,
/// giving Liquid Glass surfaces rich optical light to refract in both Light and Dark Mode.
@MainActor
public final class LiquidGlassBackdropView: UIView {
    private let baseGradient = CAGradientLayer()
    private let topGlowLayer = CAGradientLayer()
    private let bottomGlowLayer = CAGradientLayer()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        translatesAutoresizingMaskIntoConstraints = false

        baseGradient.startPoint = CGPoint(x: 0.15, y: 0.0)
        baseGradient.endPoint = CGPoint(x: 0.85, y: 1.0)
        layer.addSublayer(baseGradient)

        topGlowLayer.type = .radial
        topGlowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        topGlowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer.addSublayer(topGlowLayer)

        bottomGlowLayer.type = .radial
        bottomGlowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        bottomGlowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer.addSublayer(bottomGlowLayer)

        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: LiquidGlassBackdropView, _) in
            self.updateColors()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        baseGradient.frame = bounds
        let w = bounds.width
        let h = bounds.height
        topGlowLayer.frame = CGRect(x: -w * 0.25, y: -h * 0.12, width: w * 1.15, height: w * 1.15)
        bottomGlowLayer.frame = CGRect(x: w * 0.15, y: h * 0.52, width: w * 1.1, height: w * 1.1)
    }

    private func updateColors() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        if isDark {
            baseGradient.colors = [
                UIColor(red: 0.03, green: 0.05, blue: 0.10, alpha: 1.0).cgColor,
                UIColor(red: 0.05, green: 0.07, blue: 0.13, alpha: 1.0).cgColor,
                UIColor(red: 0.03, green: 0.04, blue: 0.08, alpha: 1.0).cgColor
            ]
            topGlowLayer.colors = [
                UIColor(red: 0.10, green: 0.36, blue: 0.72, alpha: 0.24).cgColor,
                UIColor(red: 0.10, green: 0.36, blue: 0.72, alpha: 0.0).cgColor
            ]
            bottomGlowLayer.colors = [
                UIColor(red: 0.26, green: 0.18, blue: 0.62, alpha: 0.20).cgColor,
                UIColor(red: 0.26, green: 0.18, blue: 0.62, alpha: 0.0).cgColor
            ]
        } else {
            baseGradient.colors = [
                UIColor(red: 0.93, green: 0.96, blue: 0.99, alpha: 1.0).cgColor,
                UIColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1.0).cgColor,
                UIColor(red: 0.92, green: 0.95, blue: 0.98, alpha: 1.0).cgColor
            ]
            topGlowLayer.colors = [
                UIColor(red: 0.42, green: 0.68, blue: 0.98, alpha: 0.22).cgColor,
                UIColor(red: 0.42, green: 0.68, blue: 0.98, alpha: 0.0).cgColor
            ]
            bottomGlowLayer.colors = [
                UIColor(red: 0.62, green: 0.56, blue: 0.96, alpha: 0.18).cgColor,
                UIColor(red: 0.62, green: 0.56, blue: 0.96, alpha: 0.0).cgColor
            ]
        }
    }
}

import UIKit

/// LumixFast Liquid Glass design system.
///
/// IMPORTANT: genuine iOS 26 Liquid Glass only appears when the app is **linked against the iOS 26+ SDK**
/// (Xcode 26+). An app built with Xcode 16 / iOS 18 SDK runs in compatibility mode on iOS 26: navigation bars,
/// bar buttons, segmented controls and button configurations all keep the old iOS 18 look, no matter what
/// custom views are layered on top. That is why CI now builds with Xcode 26 (see `.github/workflows/build-ios.yml`).
///
/// Everything in this file uses the real public APIs (`UIGlassEffect`, `UIButton.Configuration.glass()` /
/// `.prominentGlass()`, `UIView.cornerConfiguration`, `UIScrollView.topEdgeEffect`) behind
/// `#if compiler(>=6.2)` + `#available(iOS 26.0, *)`, and falls back to standard system materials on
/// older SDKs / iOS 17–18, so the same source still compiles everywhere.
@MainActor
public enum LiquidGlass {
    /// `true` only when compiled with the iOS 26+ SDK AND running on iOS 26+.
    public static var isNative: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return true
        }
        #endif
        return false
    }

    public enum Shape {
        case capsule
        case rounded(CGFloat)
    }

    public enum Style {
        /// Standard adaptive glass (legible over any content).
        case regular
        /// Highly transparent glass, only for use over rich media (photos).
        case clear
        /// Regular glass tinted with a color (pass a color that already includes the desired alpha).
        case tinted(UIColor)
    }

    public enum ButtonRole {
        /// Neutral glass capsule, tinted foreground.
        case standard
        /// Filled, tinted glass capsule with white foreground (primary CTA).
        case prominent
    }

    // MARK: - Buttons

    /// Creates a system glass button (`.glass()` / `.prominentGlass()` on iOS 26, `.gray()` / `.filled()` before).
    public static func makeButton(
        title: String,
        systemImage: String? = nil,
        role: ButtonRole = .standard,
        tint: UIColor = .systemBlue,
        compact: Bool = false
    ) -> UIButton {
        let button = UIButton(configuration: baseConfiguration(for: role))
        button.translatesAutoresizingMaskIntoConstraints = false
        configure(button, title: title, systemImage: systemImage, role: role, tint: tint, compact: compact)
        return button
    }

    /// Re-applies title / icon / role / tint. Switching roles morphs smoothly between glass styles on iOS 26.
    public static func configure(
        _ button: UIButton,
        title: String,
        systemImage: String? = nil,
        role: ButtonRole = .standard,
        tint: UIColor = .systemBlue,
        compact: Bool = false
    ) {
        var cfg = baseConfiguration(for: role)
        cfg.cornerStyle = .capsule
        cfg.buttonSize = compact ? .small : .medium
        cfg.imagePadding = compact ? 4 : 6
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: compact ? 11 : 14,
            weight: .semibold
        )

        var attr = AttributedString(title)
        attr.font = UIFont.systemFont(ofSize: compact ? 13 : 15, weight: .semibold)
        cfg.attributedTitle = attr
        cfg.image = systemImage.flatMap { UIImage(systemName: $0) }

        switch role {
        case .prominent:
            cfg.baseBackgroundColor = tint
            cfg.baseForegroundColor = .white
        case .standard:
            cfg.baseForegroundColor = tint
        }
        button.tintColor = tint
        button.configuration = cfg
    }

    private static func baseConfiguration(for role: ButtonRole) -> UIButton.Configuration {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return role == .prominent ? .prominentGlass() : .glass()
        }
        #endif
        return role == .prominent ? .filled() : .gray()
    }

    // MARK: - Bars & scroll edges

    /// On the iOS 26 SDK the navigation bar is already a floating Liquid Glass bar: leave it untouched
    /// (custom bar appearances break the glass). On older SDKs make it transparent so the app's own
    /// `ScrollEdgeScrimView` provides one unified frosted mask under status bar + nav bar + header.
    public static func configureNavigationBar(_ navBar: UINavigationBar?) {
        guard let navBar, !isNative else { return }
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        navBar.standardAppearance = appearance
        navBar.scrollEdgeAppearance = appearance
        navBar.compactAppearance = appearance
    }

    /// The app draws its own (taller) scroll-edge mask that also covers the pinned header controls,
    /// so hide the system's top edge effect to avoid a double blur band.
    public static func hideSystemTopEdgeEffect(of scrollView: UIScrollView) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            scrollView.topEdgeEffect.isHidden = true
            scrollView.bottomEdgeEffect.isHidden = true
        }
        #endif
    }
}

// MARK: - Glass surface

/// A Liquid Glass surface: real `UIGlassEffect` on iOS 26 SDK, system thin material + hairline rim before.
/// Add content to `contentView`.
@MainActor
public final class GlassView: UIView {
    public let effectView = UIVisualEffectView(effect: nil)
    public var contentView: UIView { effectView.contentView }

    public var shape: LiquidGlass.Shape {
        didSet { applyShape() }
    }

    private var style: LiquidGlass.Style
    private let interactive: Bool
    private let fallbackTintView = UIView()

    public init(
        style: LiquidGlass.Style = .regular,
        shape: LiquidGlass.Shape = .rounded(22),
        interactive: Bool = false
    ) {
        self.style = style
        self.shape = shape
        self.interactive = interactive
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .clear

        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)
        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        if !LiquidGlass.isNative {
            fallbackTintView.isUserInteractionEnabled = false
            fallbackTintView.translatesAutoresizingMaskIntoConstraints = false
            effectView.contentView.addSubview(fallbackTintView)
            NSLayoutConstraint.activate([
                fallbackTintView.topAnchor.constraint(equalTo: effectView.contentView.topAnchor),
                fallbackTintView.leadingAnchor.constraint(equalTo: effectView.contentView.leadingAnchor),
                fallbackTintView.trailingAnchor.constraint(equalTo: effectView.contentView.trailingAnchor),
                fallbackTintView.bottomAnchor.constraint(equalTo: effectView.contentView.bottomAnchor)
            ])
            effectView.clipsToBounds = true
            effectView.layer.cornerCurve = .continuous
            effectView.layer.borderWidth = 0.5
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOffset = CGSize(width: 0, height: 4)
            layer.shadowRadius = 14
        }

        applyStyle()
        applyShape()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: GlassView, _) in
            self.applyFallbackColors()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setStyle(_ newStyle: LiquidGlass.Style) {
        style = newStyle
        applyStyle()
    }

    private func applyStyle() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glass: UIGlassEffect
            switch style {
            case .regular:
                glass = UIGlassEffect(style: .regular)
            case .clear:
                glass = UIGlassEffect(style: .clear)
            case .tinted(let color):
                glass = UIGlassEffect(style: .regular)
                glass.tintColor = color
            }
            glass.isInteractive = interactive
            effectView.effect = glass
            return
        }
        #endif
        switch style {
        case .clear:
            effectView.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        case .regular, .tinted:
            effectView.effect = UIBlurEffect(style: .systemThinMaterial)
        }
        applyFallbackColors()
    }

    private func applyShape() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            switch shape {
            case .capsule:
                effectView.cornerConfiguration = .capsule()
            case .rounded(let radius):
                effectView.cornerConfiguration = .corners(radius: .fixed(Double(radius)))
            }
            return
        }
        #endif
        setNeedsLayout()
    }

    private func applyFallbackColors() {
        guard !LiquidGlass.isNative else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        switch style {
        case .regular:
            fallbackTintView.backgroundColor = isDark
                ? UIColor.white.withAlphaComponent(0.06)
                : UIColor.white.withAlphaComponent(0.45)
        case .clear:
            fallbackTintView.backgroundColor = .clear
        case .tinted(let color):
            fallbackTintView.backgroundColor = color
        }
        effectView.layer.borderColor = (isDark
            ? UIColor.white.withAlphaComponent(0.16)
            : UIColor.white.withAlphaComponent(0.78)).cgColor
        layer.shadowOpacity = isDark ? 0.34 : 0.08
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard !LiquidGlass.isNative else { return }
        let radius: CGFloat
        switch shape {
        case .capsule:
            radius = bounds.height / 2
        case .rounded(let value):
            radius = min(value, bounds.height / 2)
        }
        effectView.layer.cornerRadius = radius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }
}

// MARK: - Scroll edge masks

/// View whose backing layer is a `CAGradientLayer` (used as an alpha mask / dimming gradient).
@MainActor
final class GradientLayerView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradientLayer: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Frosted scroll-edge mask: combines a feathered system material blur with a soft adaptive
/// background gradient that stays opaque behind the pinned chrome and fades out cleanly over
/// `fadeLength` towards the scrolling photo grid.
@MainActor
public final class ScrollEdgeScrimView: UIView {
    public enum Edge {
        case top
        case bottom
    }

    public var fadeLength: CGFloat = 32 {
        didSet { setNeedsLayout() }
    }

    private let edge: Edge
    private let blurView: UIVisualEffectView
    private let maskGradient = GradientLayerView()
    private let tintFadeView = GradientLayerView()

    public init(edge: Edge, material: UIBlurEffect.Style = .systemThinMaterial) {
        self.edge = edge
        self.blurView = UIVisualEffectView(effect: UIBlurEffect(style: material))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        backgroundColor = .clear

        blurView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blurView)

        tintFadeView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintFadeView)

        NSLayoutConstraint.activate([
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tintFadeView.topAnchor.constraint(equalTo: topAnchor),
            tintFadeView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintFadeView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintFadeView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        // UIVisualEffectView must be masked through `mask` (a view), never `layer.mask`.
        blurView.mask = maskGradient

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ScrollEdgeScrimView, _) in
            self.updateGradients()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        maskGradient.frame = blurView.bounds
        updateGradients()
    }

    private func updateGradients() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let height = max(bounds.height, 1)
        let fade = min(fadeLength, height) / height
        let opaque = UIColor.black.cgColor
        let clear = UIColor.black.withAlphaComponent(0).cgColor

        let maskLayer = maskGradient.gradientLayer
        maskLayer.startPoint = CGPoint(x: 0.5, y: 0)
        maskLayer.endPoint = CGPoint(x: 0.5, y: 1)

        let isDark = traitCollection.userInterfaceStyle == .dark
        let baseColor = isDark
            ? UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1)
            : UIColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1)
        let tintStrong = baseColor.withAlphaComponent(isDark ? 0.78 : 0.72).cgColor
        let tintMid = baseColor.withAlphaComponent(isDark ? 0.52 : 0.44).cgColor
        let tintClear = baseColor.withAlphaComponent(0).cgColor

        let tintLayer = tintFadeView.gradientLayer
        tintLayer.startPoint = CGPoint(x: 0.5, y: 0)
        tintLayer.endPoint = CGPoint(x: 0.5, y: 1)

        switch edge {
        case .top:
            let solidEnd = NSNumber(value: Double(max(0, 1 - fade)))
            maskLayer.colors = [opaque, opaque, clear]
            maskLayer.locations = [0, solidEnd, 1]

            tintLayer.colors = [tintStrong, tintMid, tintClear]
            tintLayer.locations = [0, solidEnd, 1]
        case .bottom:
            let solidStart = NSNumber(value: Double(min(1, fade)))
            maskLayer.colors = [clear, opaque, opaque]
            maskLayer.locations = [0, solidStart, 1]

            tintLayer.colors = [tintClear, tintMid, tintStrong]
            tintLayer.locations = [0, solidStart, 1]
        }
    }
}

/// Classic photo-viewer dimming gradient (e.g. black 55% → clear) keeping white chrome legible over bright photos.
@MainActor
public final class DimmingGradientView: UIView {
    public enum Edge {
        case top
        case bottom
    }

    private let gradientView = GradientLayerView()

    public init(edge: Edge, color: UIColor = .black, maxAlpha: CGFloat = 0.55) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        gradientView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gradientView)
        NSLayoutConstraint.activate([
            gradientView.topAnchor.constraint(equalTo: topAnchor),
            gradientView.leadingAnchor.constraint(equalTo: leadingAnchor),
            gradientView.trailingAnchor.constraint(equalTo: trailingAnchor),
            gradientView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        let strong = color.withAlphaComponent(maxAlpha).cgColor
        let mid = color.withAlphaComponent(maxAlpha * 0.45).cgColor
        let none = color.withAlphaComponent(0).cgColor
        let g = gradientView.gradientLayer
        g.startPoint = CGPoint(x: 0.5, y: 0)
        g.endPoint = CGPoint(x: 0.5, y: 1)
        g.colors = (edge == .top) ? [strong, mid, none] : [none, mid, strong]
        g.locations = [0, 0.55, 1]
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Ambient backdrop

/// Soft luminous backdrop behind the gallery so glass surfaces have light and color to refract
/// even when the grid is empty. Adapts to Light / Dark Mode.
@MainActor
public final class AmbientBackdropView: UIView {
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

        for glow in [topGlowLayer, bottomGlowLayer] {
            glow.type = .radial
            glow.startPoint = CGPoint(x: 0.5, y: 0.5)
            glow.endPoint = CGPoint(x: 1.0, y: 1.0)
            layer.addSublayer(glow)
        }

        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: AmbientBackdropView, _) in
            self.updateColors()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseGradient.frame = bounds
        let w = bounds.width
        let h = bounds.height
        topGlowLayer.frame = CGRect(x: -w * 0.35, y: h * 0.18, width: w * 1.3, height: w * 1.3)
        bottomGlowLayer.frame = CGRect(x: w * 0.1, y: h * 0.55, width: w * 1.2, height: w * 1.2)
        CATransaction.commit()
    }

    private func updateColors() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        if isDark {
            baseGradient.colors = [
                UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 1).cgColor
            ]
            topGlowLayer.colors = [
                UIColor(red: 0.16, green: 0.42, blue: 0.95, alpha: 0.30).cgColor,
                UIColor(red: 0.16, green: 0.42, blue: 0.95, alpha: 0).cgColor
            ]
            bottomGlowLayer.colors = [
                UIColor(red: 0.55, green: 0.28, blue: 0.92, alpha: 0.24).cgColor,
                UIColor(red: 0.55, green: 0.28, blue: 0.92, alpha: 0).cgColor
            ]
        } else {
            baseGradient.colors = [
                UIColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1).cgColor,
                UIColor(red: 0.93, green: 0.94, blue: 0.98, alpha: 1).cgColor
            ]
            topGlowLayer.colors = [
                UIColor(red: 0.35, green: 0.62, blue: 1.0, alpha: 0.30).cgColor,
                UIColor(red: 0.35, green: 0.62, blue: 1.0, alpha: 0).cgColor
            ]
            bottomGlowLayer.colors = [
                UIColor(red: 0.72, green: 0.52, blue: 1.0, alpha: 0.26).cgColor,
                UIColor(red: 0.72, green: 0.52, blue: 1.0, alpha: 0).cgColor
            ]
        }
    }
}

import UIKit

// MARK: - Design Tokens & Apple Settings Icon Badges

@MainActor
public enum LumixTheme {
    /// Apple Photos-style ultra-thin gap between full-bleed sharp-corner grid tiles.
    public static let gridSpacing: CGFloat = 1.5
    /// Single-column vertical gap for large review tiles.
    public static let singleColumnSpacing: CGFloat = 3.0
    /// Standard iOS grouped card corner radius.
    public static let cardCornerRadius: CGFloat = 16
    /// Unified restrained dark translucent badge fill over photography (replaces garish colored pills).
    public static let mediaBadgeBackground: UIColor = UIColor.black.withAlphaComponent(0.58)
    /// Neutral selection dimming wash matching Apple Photos.
    public static let selectionWashColor: UIColor = UIColor.black.withAlphaComponent(0.24)

    /// Renders a uniform Apple Settings-style rounded tinted icon square with a centered white SF Symbol.
    /// Ensures pixel-perfect left text alignment across every row in `.insetGrouped` tables.
    public static func settingsIcon(
        systemName: String,
        backgroundColor: UIColor,
        size: CGFloat = 29
    ) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { _ in
            let rect = CGRect(origin: .zero, size: CGSize(width: size, height: size))
            let path = UIBezierPath(roundedRect: rect, cornerRadius: size * 0.23)
            backgroundColor.setFill()
            path.fill()

            let cfg = UIImage.SymbolConfiguration(pointSize: size * 0.50, weight: .semibold)
            if let symbol = UIImage(systemName: systemName, withConfiguration: cfg)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symSize = symbol.size
                let origin = CGPoint(
                    x: (size - symSize.width) / 2.0,
                    y: (size - symSize.height) / 2.0
                )
                symbol.draw(in: CGRect(origin: origin, size: symSize))
            }
        }
        return image.withRenderingMode(.alwaysOriginal)
    }
}

// MARK: - Grid Zoom Density (1 / 2 / 4 / 8 Columns) & Aspect Mode

public enum GalleryGridColumns: Int, CaseIterable, Sendable {
    case one = 1
    case two = 2
    case four = 4
    case eight = 8

    public static let defaultColumns: GalleryGridColumns = .four
    public static let transferColumns: [GalleryGridColumns] = [.four, .eight]
    public static let albumsColumns: [GalleryGridColumns] = [.one, .two, .four, .eight]

    public var title: String {
        switch self {
        case .one: return L10n.tr("grid.columns.one")
        case .two: return L10n.tr("grid.columns.two")
        case .four: return L10n.tr("grid.columns.four")
        case .eight: return L10n.tr("grid.columns.eight")
        }
    }

    public var shortLabel: String {
        L10n.tr("grid.columns.short", rawValue)
    }

    /// Pinch open (zoom in → larger tiles, fewer columns).
    public var zoomedIn: GalleryGridColumns? {
        switch self {
        case .eight: return .four
        case .four: return .two
        case .two: return .one
        case .one: return nil
        }
    }

    /// Pinch close (zoom out → smaller tiles, more columns).
    public var zoomedOut: GalleryGridColumns? {
        switch self {
        case .one: return .two
        case .two: return .four
        case .four: return .eight
        case .eight: return nil
        }
    }

    /// Ordered zoom level index from densest (`0` = 8 cols) to largest (`3` = 1 col).
    public var levelIndex: Int {
        switch self {
        case .eight: return 0
        case .four: return 1
        case .two: return 2
        case .one: return 3
        }
    }

    public static func fromLevelIndex(_ index: Int) -> GalleryGridColumns {
        switch index {
        case ...0: return .eight
        case 1: return .four
        case 2: return .two
        default: return .one
        }
    }

    /// Hide text corner badges at 8-column contact-sheet density so tiny thumbnails remain unobstructed.
    public var showsCornerBadges: Bool {
        self != .eight
    }

    /// Use smaller selection badges at 8-column density.
    public var showsCompactSelection: Bool {
        self == .eight
    }
}

public enum GalleryAspectMode: String, CaseIterable, Sendable {
    case square = "square"
    case aspectFit = "aspectFit"

    public var title: String {
        switch self {
        case .square: return L10n.tr("grid.aspect.square")
        case .aspectFit: return L10n.tr("grid.aspect.aspect_fit")
        }
    }

    public var systemImage: String {
        switch self {
        case .square: return "square.grid.2x2"
        case .aspectFit: return "rectangle.3.group"
        }
    }
}

@MainActor
public struct GalleryGridPreferences {
    private let columnsKey: String
    private let aspectKey: String
    public let allowedColumns: [GalleryGridColumns]

    public init(
        storageKey: String,
        allowedColumns: [GalleryGridColumns] = GalleryGridColumns.allCases
    ) {
        self.columnsKey = "com.lumixfast.grid.columns.\(storageKey)"
        self.aspectKey = "com.lumixfast.grid.aspect.\(storageKey)"
        self.allowedColumns = allowedColumns.isEmpty ? GalleryGridColumns.allCases : allowedColumns
    }

    public var columns: GalleryGridColumns {
        get {
            let raw = UserDefaults.standard.integer(forKey: columnsKey)
            if let saved = GalleryGridColumns(rawValue: raw), allowedColumns.contains(saved) {
                return saved
            }
            if allowedColumns.contains(.defaultColumns) {
                return .defaultColumns
            }
            return allowedColumns[0]
        }
        nonmutating set {
            let sanitized: GalleryGridColumns
            if allowedColumns.contains(newValue) {
                sanitized = newValue
            } else if allowedColumns.contains(.defaultColumns) {
                sanitized = .defaultColumns
            } else {
                sanitized = allowedColumns[0]
            }
            UserDefaults.standard.set(sanitized.rawValue, forKey: columnsKey)
        }
    }

    public var aspectMode: GalleryAspectMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: aspectKey),
               let mode = GalleryAspectMode(rawValue: raw) {
                return mode
            }
            return .square
        }
        nonmutating set {
            UserDefaults.standard.set(newValue.rawValue, forKey: aspectKey)
        }
    }
}

// MARK: - Shared Apple Photos Compositional Layout & Pinch-to-Zoom

@MainActor
public enum GalleryGridLayoutFactory {
    public static func makeLayout(
        columns: GalleryGridColumns,
        includeDateHeaders: Bool = true
    ) -> UICollectionViewCompositionalLayout {
        let count = columns.rawValue
        let spacing: CGFloat = (columns == .one) ? LumixTheme.singleColumnSpacing : LumixTheme.gridSpacing
        let rowHeightFraction: CGFloat = (columns == .one) ? 0.84 : (1.0 / CGFloat(count))

        return UICollectionViewCompositionalLayout { _, _ in
            let itemSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0 / CGFloat(count)),
                heightDimension: .fractionalHeight(1.0)
            )
            let item = NSCollectionLayoutItem(layoutSize: itemSize)

            let groupSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .fractionalWidth(rowHeightFraction)
            )
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: groupSize,
                repeatingSubitem: item,
                count: count
            )
            group.interItemSpacing = .fixed(spacing)

            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 18, trailing: 0)

            if includeDateHeaders {
                let headerSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .absolute(40)
                )
                let header = NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: headerSize,
                    elementKind: UICollectionView.elementKindSectionHeader,
                    alignment: .top
                )
                section.boundarySupplementaryItems = [header]
            }
            return section
        }
    }

    public static func applyTransition(
        to collectionView: UICollectionView,
        columns: GalleryGridColumns,
        anchorIndexPath: IndexPath?,
        includeDateHeaders: Bool = true
    ) {
        let fallbackAnchor = anchorIndexPath ?? centeredVisibleIndexPath(in: collectionView)
        let newLayout = makeLayout(columns: columns, includeDateHeaders: includeDateHeaders)
        collectionView.setCollectionViewLayout(newLayout, animated: true) { _ in
            guard let target = fallbackAnchor,
                  target.section < collectionView.numberOfSections,
                  target.item < collectionView.numberOfItems(inSection: target.section) else { return }
            if !collectionView.indexPathsForVisibleItems.contains(target) {
                collectionView.scrollToItem(at: target, at: .centeredVertically, animated: false)
            }
        }
    }

    public static func centeredVisibleIndexPath(in collectionView: UICollectionView) -> IndexPath? {
        let center = CGPoint(
            x: collectionView.bounds.midX,
            y: collectionView.contentOffset.y + collectionView.bounds.height * 0.42
        )
        if let exact = collectionView.indexPathForItem(at: center) {
            return exact
        }
        let sorted = collectionView.indexPathsForVisibleItems.sorted()
        guard !sorted.isEmpty else { return nil }
        return sorted[sorted.count / 2]
    }
}

@MainActor
public final class GalleryPinchZoomHandler: NSObject, UIGestureRecognizerDelegate {
    private weak var collectionView: UICollectionView?
    private let includeDateHeaders: Bool
    private let orderedTiers: [GalleryGridColumns]
    private let currentColumns: () -> GalleryGridColumns
    private let onApplyColumnsImmediate: (GalleryGridColumns) -> Void
    private let onPinchStateChanged: ((Bool) -> Void)?
    private let onInteractionEnded: (GalleryGridColumns) -> Void

    /// Calibrated so a single two-finger sweep from fingertips touching (~64pt) out to
    /// ~80% of the screen diagonal traverses all transitions smoothly in both directions.
    private static let fullSweepDiagonalRatio: CGFloat = 0.80
    private static let baselineTouchSpan: CGFloat = 64
    private static let minFullSweepDistance: CGFloat = 240
    private static let maxFullSweepDistance: CGFloat = 780

    /// Crossing ±0.52 of a step switches column tier cleanly (with natural 0.04 hysteresis against flicker).
    private static let switchThreshold: CGFloat = 0.52
    private static let crossDissolveDuration: TimeInterval = 0.20

    private lazy var pinchGesture: UIPinchGestureRecognizer = {
        let g = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        g.delegate = self
        return g
    }()

    private var isInteracting = false
    private var liveLevel: Int = 0
    private var startLevel: CGFloat = 0
    private var currentLevel: CGFloat = 0
    private var startSpan: CGFloat = 0
    private var startCentroidInHost: CGPoint = .zero
    private var lastCentroidOffset: CGPoint = .zero

    private var lastSampleLevel: CGFloat = 0
    private var lastSampleTimestamp: CFTimeInterval = 0
    private var filteredLevelVelocity: CGFloat = 0

    private var anchorIndexPath: IndexPath?
    private var liveAnchorCenter: CGPoint = .zero
    private var savedHostClipsToBounds: Bool?

    private var dissolveSnapshotView: UIView?
    private var dissolveAnimator: UIViewPropertyAnimator?
    private var settleAnimator: UIViewPropertyAnimator?

    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    public init(
        collectionView: UICollectionView,
        includeDateHeaders: Bool = true,
        allowedColumns: [GalleryGridColumns] = GalleryGridColumns.allCases,
        currentColumns: @escaping () -> GalleryGridColumns,
        onApplyColumnsImmediate: @escaping (GalleryGridColumns) -> Void,
        onPinchStateChanged: ((Bool) -> Void)? = nil,
        onInteractionEnded: @escaping (GalleryGridColumns) -> Void
    ) {
        let tiers = allowedColumns.isEmpty ? GalleryGridColumns.allCases : allowedColumns
        // Order from densest (most columns = index 0) to largest (fewest columns = max index).
        self.orderedTiers = tiers.sorted { $0.rawValue > $1.rawValue }
        self.collectionView = collectionView
        self.includeDateHeaders = includeDateHeaders
        self.currentColumns = currentColumns
        self.onApplyColumnsImmediate = onApplyColumnsImmediate
        self.onPinchStateChanged = onPinchStateChanged
        self.onInteractionEnded = onInteractionEnded
        super.init()

        let initialIdx = self.orderedTiers.firstIndex(of: currentColumns()) ?? 0
        self.liveLevel = initialIdx
        self.startLevel = CGFloat(initialIdx)
        self.currentLevel = CGFloat(initialIdx)

        collectionView.addGestureRecognizer(pinchGesture)
    }

    private func tierIndex(for columns: GalleryGridColumns) -> Int {
        if let exact = orderedTiers.firstIndex(of: columns) {
            return exact
        }
        return orderedTiers.enumerated().min(by: {
            abs($0.element.rawValue - columns.rawValue) < abs($1.element.rawValue - columns.rawValue)
        })?.offset ?? 0
    }

    private func columns(forTierIndex index: Int) -> GalleryGridColumns {
        guard !orderedTiers.isEmpty else { return .defaultColumns }
        let clamped = max(0, min(orderedTiers.count - 1, index))
        return orderedTiers[clamped]
    }

    /// Immediately finishes any in-flight dissolve or spring settle (e.g. if user picks columns from menu).
    public func cancelActiveTransitionIfNeeded() {
        guard isInteracting || dissolveSnapshotView != nil || settleAnimator != nil else { return }
        clearDissolveOverlay()
        settleAnimator?.stopAnimation(true)
        settleAnimator = nil
        if let cv = collectionView {
            let finalCols = columns(forTierIndex: liveLevel)
            restoreCollectionView(cv: cv, finalColumns: finalCols, notifyEnded: isInteracting)
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pinchGesture,
              let cv = collectionView,
              cv.numberOfSections > 0 else {
            return false
        }
        for s in 0..<cv.numberOfSections where cv.numberOfItems(inSection: s) > 0 {
            return true
        }
        return false
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - Gesture Handling

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let cv = collectionView, let host = cv.superview else { return }

        switch gesture.state {
        case .began:
            if settleAnimator != nil {
                settleAnimator?.stopAnimation(true)
                settleAnimator = nil
                clearDissolveOverlay()
                cv.transform = .identity
                cv.alpha = 1.0
            }
            guard let initialSpan = fingerSpan(of: gesture, in: host) else { return }

            let wasInteracting = isInteracting
            isInteracting = true
            impactHaptic.prepare()
            if !wasInteracting {
                onPinchStateChanged?(true)
                savedHostClipsToBounds = host.clipsToBounds
                host.clipsToBounds = true
                cv.isScrollEnabled = false
            }

            let startCols = currentColumns()
            liveLevel = tierIndex(for: startCols)
            startLevel = CGFloat(liveLevel)
            currentLevel = startLevel
            startSpan = initialSpan
            startCentroidInHost = gesture.location(in: host)
            lastCentroidOffset = .zero

            lastSampleLevel = currentLevel
            lastSampleTimestamp = CACurrentMediaTime()
            filteredLevelVelocity = 0

            let ptInCV = gesture.location(in: cv)
            let resolvedIP = cv.indexPathForItem(at: ptInCV)
                ?? GalleryGridLayoutFactory.centeredVisibleIndexPath(in: cv)
            anchorIndexPath = resolvedIP
            liveAnchorCenter = anchorCenterInHost(for: resolvedIP, in: cv)

        case .changed:
            guard isInteracting, let span = fingerSpan(of: gesture, in: host) else { return }

            let step = stepDistance(for: host)
            let rawLevel = startLevel + (span - startSpan) / step
            let now = CACurrentMediaTime()
            let dt = now - lastSampleTimestamp
            if dt > 0.002 {
                let instVel = (rawLevel - lastSampleLevel) / CGFloat(dt)
                filteredLevelVelocity = filteredLevelVelocity * 0.65 + instVel * 0.35
                lastSampleLevel = rawLevel
                lastSampleTimestamp = now
            }

            let centroid = gesture.location(in: host)
            lastCentroidOffset = CGPoint(
                x: centroid.x - startCentroidInHost.x,
                y: centroid.y - startCentroidInHost.y
            )
            currentLevel = rawLevel

            // Switch discrete layout with a crisp 0.20s cross-dissolve whenever crossing ±0.52 of a step.
            let maxLevel = max(0, orderedTiers.count - 1)
            var guardCount = 0
            while guardCount < 4 {
                guardCount += 1
                let localDelta = rawLevel - CGFloat(liveLevel)
                if localDelta >= Self.switchThreshold, liveLevel < maxLevel {
                    performThresholdCrossfade(to: liveLevel + 1, zoomingIn: true, cv: cv, host: host)
                    continue
                }
                if localDelta <= -Self.switchThreshold, liveLevel > 0 {
                    performThresholdCrossfade(to: liveLevel - 1, zoomingIn: false, cv: cv, host: host)
                    continue
                }
                break
            }

            applyLiveFollowTransform(rawLevel: rawLevel, centroidOffset: lastCentroidOffset, cv: cv)

        case .ended, .cancelled, .failed:
            guard isInteracting else { return }

            // Velocity-aware flick support on release if fingers were moving decisively toward next tier.
            if gesture.state == .ended {
                let maxLevel = max(0, orderedTiers.count - 1)
                let localDelta = currentLevel - CGFloat(liveLevel)
                if localDelta > 0.16 && filteredLevelVelocity > 1.15 && liveLevel < maxLevel {
                    performThresholdCrossfade(to: liveLevel + 1, zoomingIn: true, cv: cv, host: host)
                } else if localDelta < -0.16 && filteredLevelVelocity < -1.15 && liveLevel > 0 {
                    performThresholdCrossfade(to: liveLevel - 1, zoomingIn: false, cv: cv, host: host)
                }
            }

            springSettleToIdentity(cv: cv)

        default:
            break
        }
    }

    // MARK: - Single-Layer Follow & Clean 0.20s Threshold Crossfade

    private func applyLiveFollowTransform(
        rawLevel: CGFloat,
        centroidOffset: CGPoint,
        cv: UICollectionView
    ) {
        let maxLevel = max(0, orderedTiers.count - 1)
        let localDelta = rawLevel - CGFloat(liveLevel)

        let scale: CGFloat
        let clampToViewport: Bool
        let anchor: CGPoint

        if liveLevel == maxLevel && localDelta > 0 {
            // Soft rubber-band stretch past maximum zoom tier.
            let damped = 0.19 * CGFloat(tanh(Double(localDelta / 0.55)))
            scale = pow(CGFloat(2.0), damped)
            clampToViewport = true
            anchor = liveAnchorCenter
        } else if liveLevel == 0 && localDelta < 0 {
            // Soft rubber-band compress past minimum zoom tier.
            let damped = 0.11 * CGFloat(tanh(Double(-localDelta / 0.55)))
            scale = pow(CGFloat(2.0), -damped)
            clampToViewport = false
            anchor = cv.center
        } else if localDelta >= 0 {
            // Zooming in within tier: full-bleed 1.00x -> ~1.28x (zero side margins).
            scale = pow(CGFloat(1.60), localDelta)
            clampToViewport = true
            anchor = liveAnchorCenter
        } else {
            // Zooming out within tier: crisp single-layer shrink 1.00x -> ~0.88x (zero ghosting).
            scale = pow(CGFloat(1.28), localDelta)
            clampToViewport = false
            anchor = liveAnchorCenter
        }

        let panDamp: CGFloat = clampToViewport ? 0.20 : 0.14
        let destination = CGPoint(
            x: anchor.x + centroidOffset.x * panDamp,
            y: anchor.y + centroidOffset.y * panDamp
        )
        cv.transform = makeAnchoredTransform(
            view: cv,
            anchorInHost: anchor,
            destinationInHost: destination,
            scale: scale,
            clampToViewport: clampToViewport
        )
    }

    private func performThresholdCrossfade(
        to nextLevel: Int,
        zoomingIn: Bool,
        cv: UICollectionView,
        host: UIView
    ) {
        // Always remove any previous dissolve snapshot first so snapshots never stack or get re-captured.
        clearDissolveOverlay()

        let outgoingTransform = cv.transform
        let outgoingAnchorY = liveAnchorCenter.y

        // Capture untransformed GPU snapshot (< 1ms) and restore outgoing transform synchronously in same frame.
        cv.transform = .identity
        let snapshot = cv.snapshotView(afterScreenUpdates: false)
        if let snapshot {
            snapshot.isUserInteractionEnabled = false
            snapshot.bounds = cv.bounds
            snapshot.center = cv.center
            snapshot.transform = outgoingTransform
            snapshot.alpha = 1.0
            host.insertSubview(snapshot, aboveSubview: cv)
            dissolveSnapshotView = snapshot
        }

        // Switch real collectionView immediately to the new column layout aligned to the anchor photo.
        let nextCols = columns(forTierIndex: nextLevel)
        liveLevel = nextLevel
        onApplyColumnsImmediate(nextCols)

        let layout = GalleryGridLayoutFactory.makeLayout(columns: nextCols, includeDateHeaders: includeDateHeaders)
        cv.setCollectionViewLayout(layout, animated: false)
        cv.layoutIfNeeded()

        if let ip = anchorIndexPath,
           ip.section < cv.numberOfSections,
           ip.item < cv.numberOfItems(inSection: ip.section),
           let attrs = cv.layoutAttributesForItem(at: ip) {
            let cvOriginY = cv.center.y - cv.bounds.height * 0.5
            let desiredOffsetY = cvOriginY + attrs.frame.midY - outgoingAnchorY
            let minY = -cv.adjustedContentInset.top
            let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            let clampedY = min(maxY, max(minY, desiredOffsetY))
            cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: clampedY)
            cv.layoutIfNeeded()
        }

        liveAnchorCenter = anchorCenterInHost(for: anchorIndexPath, in: cv)
        impactHaptic.impactOccurred()

        // Animate outgoing snapshot cleanly out in 0.20s so the grid crossfades smoothly with ZERO lingering ghosting.
        if let snapshot {
            let endScaleMultiplier: CGFloat = zoomingIn ? 1.12 : 0.90
            let animator = UIViewPropertyAnimator(duration: Self.crossDissolveDuration, curve: .easeOut) {
                snapshot.alpha = 0.0
                snapshot.transform = outgoingTransform.scaledBy(x: endScaleMultiplier, y: endScaleMultiplier)
            }
            animator.addCompletion { [weak self, weak snapshot] _ in
                snapshot?.removeFromSuperview()
                if self?.dissolveSnapshotView === snapshot {
                    self?.dissolveSnapshotView = nil
                    self?.dissolveAnimator = nil
                }
            }
            dissolveAnimator = animator
            animator.startAnimation()
        }
    }

    private func springSettleToIdentity(cv: UICollectionView) {
        settleAnimator?.stopAnimation(true)
        settleAnimator = nil

        let finalCols = columns(forTierIndex: liveLevel)
        if cv.transform == .identity {
            restoreCollectionView(cv: cv, finalColumns: finalCols, notifyEnded: true)
            return
        }

        let spring = UISpringTimingParameters(dampingRatio: 0.86, initialVelocity: .zero)
        let animator = UIViewPropertyAnimator(duration: 0.32, timingParameters: spring)
        animator.addAnimations {
            cv.transform = .identity
        }
        animator.addCompletion { [weak self] _ in
            guard let self, let cv = self.collectionView else { return }
            self.settleAnimator = nil
            self.clearDissolveOverlay()
            self.restoreCollectionView(cv: cv, finalColumns: finalCols, notifyEnded: true)
        }
        settleAnimator = animator
        animator.startAnimation()
    }

    private func clearDissolveOverlay() {
        dissolveAnimator?.stopAnimation(true)
        dissolveAnimator = nil
        dissolveSnapshotView?.removeFromSuperview()
        dissolveSnapshotView = nil
    }

    private func restoreCollectionView(
        cv: UICollectionView,
        finalColumns: GalleryGridColumns,
        notifyEnded: Bool
    ) {
        clearDissolveOverlay()
        cv.transform = .identity
        cv.alpha = 1.0
        cv.isScrollEnabled = true

        if let saved = savedHostClipsToBounds, let host = cv.superview {
            host.clipsToBounds = saved
        }
        savedHostClipsToBounds = nil
        anchorIndexPath = nil
        lastCentroidOffset = .zero
        filteredLevelVelocity = 0
        isInteracting = false

        if notifyEnded {
            onPinchStateChanged?(false)
            onInteractionEnded(finalColumns)
        }
    }

    // MARK: - Geometry Helpers

    private func fingerSpan(of gesture: UIPinchGestureRecognizer, in view: UIView) -> CGFloat? {
        guard gesture.numberOfTouches >= 2 else { return nil }
        let p0 = gesture.location(ofTouch: 0, in: view)
        let p1 = gesture.location(ofTouch: 1, in: view)
        return hypot(p1.x - p0.x, p1.y - p0.y)
    }

    private func stepDistance(for host: UIView) -> CGFloat {
        let diag = hypot(max(host.bounds.width, 320), max(host.bounds.height, 480))
        let rawSweep = diag * Self.fullSweepDiagonalRatio - Self.baselineTouchSpan
        let fullSweep = min(Self.maxFullSweepDistance, max(Self.minFullSweepDistance, rawSweep))
        let steps = CGFloat(max(1, orderedTiers.count - 1))
        return min(220, max(150, fullSweep / steps))
    }

    private func anchorCenterInHost(for indexPath: IndexPath?, in cv: UICollectionView) -> CGPoint {
        let cvOriginX = cv.center.x - cv.bounds.width * 0.5
        let cvOriginY = cv.center.y - cv.bounds.height * 0.5
        if let ip = indexPath,
           ip.section < cv.numberOfSections,
           ip.item < cv.numberOfItems(inSection: ip.section),
           let attrs = cv.layoutAttributesForItem(at: ip) {
            return CGPoint(
                x: cvOriginX + attrs.frame.midX - cv.contentOffset.x,
                y: cvOriginY + attrs.frame.midY - cv.contentOffset.y
            )
        }
        return cv.center
    }

    private func makeAnchoredTransform(
        view: UIView,
        anchorInHost: CGPoint,
        destinationInHost: CGPoint,
        scale: CGFloat,
        clampToViewport: Bool
    ) -> CGAffineTransform {
        let center = view.center
        var tx = (destinationInHost.x - center.x) - scale * (anchorInHost.x - center.x)
        var ty = (destinationInHost.y - center.y) - scale * (anchorInHost.y - center.y)

        if clampToViewport && scale >= 1.0 {
            let maxTx = (scale - 1.0) * view.bounds.width * 0.5
            let maxTy = (scale - 1.0) * view.bounds.height * 0.5
            tx = min(maxTx, max(-maxTx, tx))
            ty = min(maxTy, max(-maxTy, ty))
        }

        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
    }
}

// MARK: - Apple Photos-Style Drag / Swipe Batch Selection with Edge Auto-Scroll

/// Enables native iOS Photos-style horizontal/diagonal swipe range selection while in selection mode:
/// - Inactive (`isEnabled == false`) outside selection mode so normal scrolling has zero gesture overhead.
/// - Inside selection mode, horizontal sweeps engage continuous range selection/deselection across rows
///   and date sections without skipping cells, while vertical drags continue to scroll normally.
/// - Reversing the finger cleanly reverts swept items back to their pre-drag selection state.
/// - Smoothly auto-scrolls the collection view when dragging near the top or bottom edges.
@MainActor
public final class GalleryDragSelectHandler: NSObject, UIGestureRecognizerDelegate {
    private weak var collectionView: UICollectionView?
    private let orderedItemIDs: () -> [String]
    private let itemIDAtIndexPath: (IndexPath) -> String?
    private let currentSelectedIDs: () -> Set<String>
    private let onApplySelection: (Set<String>, Set<String>) -> Void

    private lazy var panGesture: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        g.maximumNumberOfTouches = 1
        g.delegate = self
        g.isEnabled = false
        return g
    }()

    public var isEnabled: Bool = false {
        didSet {
            panGesture.isEnabled = isEnabled
            if !isEnabled {
                stopAutoScroll()
                resetDragState()
            }
        }
    }

    private var cachedOrder: [String] = []
    private var cachedIndexByID: [String: Int] = [:]
    private var baselineSelection: Set<String> = []
    private var anchorFlatIndex: Int?
    private var lastAppliedFlatIndex: Int?
    private var targetSelectState = true
    private var lastPanPointInView: CGPoint = .zero
    private var autoScrollVelocity: CGFloat = 0

    private nonisolated(unsafe) var displayLink: CADisplayLink?
    private let haptic = UISelectionFeedbackGenerator()

    public init(
        collectionView: UICollectionView,
        orderedItemIDs: @escaping () -> [String],
        itemIDAtIndexPath: @escaping (IndexPath) -> String?,
        currentSelectedIDs: @escaping () -> Set<String>,
        onApplySelection: @escaping (_ newSelection: Set<String>, _ changedIDs: Set<String>) -> Void
    ) {
        self.collectionView = collectionView
        self.orderedItemIDs = orderedItemIDs
        self.itemIDAtIndexPath = itemIDAtIndexPath
        self.currentSelectedIDs = currentSelectedIDs
        self.onApplySelection = onApplySelection
        super.init()

        collectionView.addGestureRecognizer(panGesture)
        collectionView.panGestureRecognizer.require(toFail: panGesture)
    }

    deinit {
        displayLink?.invalidate()
    }

    // MARK: - UIGestureRecognizerDelegate

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled,
              gestureRecognizer === panGesture,
              let cv = collectionView else {
            return false
        }
        let velocity = panGesture.velocity(in: cv)
        // Horizontal or moderately diagonal swipe starts range selection; vertical swipe scrolls grid normally.
        guard abs(velocity.x) > abs(velocity.y) * 0.72 else {
            return false
        }
        let location = panGesture.location(in: cv)
        return resolveItemID(at: location, in: cv) != nil
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - Drag Selection State Machine

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let cv = collectionView else { return }

        switch gesture.state {
        case .began:
            let order = orderedItemIDs()
            guard !order.isEmpty else { return }
            cachedOrder = order
            cachedIndexByID = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
            baselineSelection = currentSelectedIDs()

            let ptInCV = gesture.location(in: cv)
            lastPanPointInView = gesture.location(in: cv.superview ?? cv)
            guard let startID = resolveItemID(at: ptInCV, in: cv),
                  let startIdx = cachedIndexByID[startID] else {
                resetDragState()
                return
            }

            anchorFlatIndex = startIdx
            lastAppliedFlatIndex = nil
            targetSelectState = !baselineSelection.contains(startID)
            haptic.prepare()
            applyRange(to: startIdx)

        case .changed:
            guard anchorFlatIndex != nil else { return }
            let ptInCV = gesture.location(in: cv)
            lastPanPointInView = gesture.location(in: cv.superview ?? cv)
            if let currentID = resolveItemID(at: ptInCV, in: cv),
               let currentIdx = cachedIndexByID[currentID] {
                applyRange(to: currentIdx)
            }
            updateAutoScrollSpeed(for: gesture)

        case .ended, .cancelled, .failed:
            stopAutoScroll()
            resetDragState()

        default:
            break
        }
    }

    private func applyRange(to currentIdx: Int) {
        guard let anchor = anchorFlatIndex,
              currentIdx != lastAppliedFlatIndex else { return }
        lastAppliedFlatIndex = currentIdx

        let lo = max(0, min(anchor, currentIdx))
        let hi = min(cachedOrder.count - 1, max(anchor, currentIdx))
        guard lo <= hi else { return }

        var nextSelection = baselineSelection
        if targetSelectState {
            for idx in lo...hi {
                nextSelection.insert(cachedOrder[idx])
            }
        } else {
            for idx in lo...hi {
                nextSelection.remove(cachedOrder[idx])
            }
        }

        let previous = currentSelectedIDs()
        let changed = nextSelection.symmetricDifference(previous)
        guard !changed.isEmpty else { return }
        haptic.selectionChanged()
        onApplySelection(nextSelection, changed)
    }

    private func resolveItemID(at point: CGPoint, in cv: UICollectionView) -> String? {
        if let ip = cv.indexPathForItem(at: point),
           let id = itemIDAtIndexPath(ip) {
            return id
        }
        // Bridge 1.5pt tile gaps and date section headers smoothly by finding the nearest visible item.
        var bestIP: IndexPath?
        var bestDistSq: CGFloat = .greatestFiniteMagnitude
        for ip in cv.indexPathsForVisibleItems {
            guard let attrs = cv.layoutAttributesForItem(at: ip) else { continue }
            let frame = attrs.frame
            let clampedX = min(max(point.x, frame.minX), frame.maxX)
            let clampedY = min(max(point.y, frame.minY), frame.maxY)
            let dx = point.x - clampedX
            let dy = point.y - clampedY
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestIP = ip
            }
        }
        guard let bestIP, bestDistSq <= 48 * 48 else { return nil }
        return itemIDAtIndexPath(bestIP)
    }

    // MARK: - Smooth Edge Auto-Scrolling

    private func updateAutoScrollSpeed(for gesture: UIPanGestureRecognizer) {
        guard let cv = collectionView else { return }
        let host = cv.superview ?? cv
        let pt = gesture.location(in: host)
        let topEdge = cv.frame.minY + cv.adjustedContentInset.top + 56
        let bottomEdge = cv.frame.maxY - cv.adjustedContentInset.bottom - 56

        if pt.y < topEdge {
            let ratio = min(1.0, max(0.0, (topEdge - pt.y) / 72))
            autoScrollVelocity = -(4.0 + ratio * 14.0)
            startAutoScrollIfNeeded()
        } else if pt.y > bottomEdge {
            let ratio = min(1.0, max(0.0, (pt.y - bottomEdge) / 72))
            autoScrollVelocity = 4.0 + ratio * 14.0
            startAutoScrollIfNeeded()
        } else {
            autoScrollVelocity = 0
            stopAutoScroll()
        }
    }

    private func startAutoScrollIfNeeded() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleAutoScrollTick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopAutoScroll() {
        displayLink?.invalidate()
        displayLink = nil
        autoScrollVelocity = 0
    }

    @objc private func handleAutoScrollTick() {
        guard let cv = collectionView,
              anchorFlatIndex != nil,
              abs(autoScrollVelocity) > 0.1 else {
            stopAutoScroll()
            return
        }

        let minOffsetY = -cv.adjustedContentInset.top
        let maxOffsetY = max(minOffsetY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        let nextY = min(maxOffsetY, max(minOffsetY, cv.contentOffset.y + autoScrollVelocity))
        if abs(nextY - cv.contentOffset.y) < 0.2 {
            return
        }
        cv.contentOffset.y = nextY

        let host = cv.superview ?? cv
        let ptInCV = host.convert(lastPanPointInView, to: cv)
        if let currentID = resolveItemID(at: ptInCV, in: cv),
           let currentIdx = cachedIndexByID[currentID] {
            applyRange(to: currentIdx)
        }
    }

    private func resetDragState() {
        cachedOrder.removeAll(keepingCapacity: true)
        cachedIndexByID.removeAll(keepingCapacity: true)
        baselineSelection.removeAll(keepingCapacity: true)
        anchorFlatIndex = nil
        lastAppliedFlatIndex = nil
    }
}

// MARK: - Shared Date Section Grouping & Header View

public struct GalleryDateSection<Item> {
    public let key: String
    public let title: String
    public let items: [Item]

    public init(key: String, title: String, items: [Item]) {
        self.key = key
        self.title = title
        self.items = items
    }
}

@MainActor
public enum GalleryDateGrouping {
    private static var cachedLocaleId: String = ""
    private static let sameYearFormatter = DateFormatter()
    private static let otherYearFormatter = DateFormatter()

    private static func syncFormattersIfNeeded() {
        let locale = L10n.locale
        guard cachedLocaleId != locale.identifier else { return }
        cachedLocaleId = locale.identifier
        sameYearFormatter.locale = locale
        sameYearFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMd", options: 0, locale: locale) ?? "MMM d"
        otherYearFormatter.locale = locale
        otherYearFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "yMMMd", options: 0, locale: locale) ?? "yyyy MMM d"
    }

    public static func group<Item>(_ items: [Item], dateOf: (Item) -> Date?) -> [GalleryDateSection<Item>] {
        guard !items.isEmpty else { return [] }
        syncFormattersIfNeeded()
        let calendar = Calendar.current
        let now = Date()
        let todayComps = calendar.dateComponents([.year, .month, .day], from: now)
        let currentYear = todayComps.year ?? 0
        let todayStamp = currentYear * 10000 + (todayComps.month ?? 0) * 100 + (todayComps.day ?? 0)
        let yesterdayComps = calendar.date(byAdding: .day, value: -1, to: now).map {
            calendar.dateComponents([.year, .month, .day], from: $0)
        }
        let yesterdayStamp = (yesterdayComps?.year ?? 0) * 10000 + (yesterdayComps?.month ?? 0) * 100 + (yesterdayComps?.day ?? 0)
        let unknownTitle = L10n.tr("albums.date.unknown")
        let todayTitle = L10n.tr("albums.date.today")
        let yesterdayTitle = L10n.tr("albums.date.yesterday")

        var orderedKeys: [String] = []
        var grouped: [String: [Item]] = [:]
        var titles: [String: String] = [:]
        var dayCache: [Int: (key: String, title: String)] = [:]

        for item in items {
            let rawDate = dateOf(item)
            let key: String
            let title: String
            if let date = rawDate, date != .distantPast {
                let comps = calendar.dateComponents([.year, .month, .day], from: date)
                let y = comps.year ?? 0
                let m = comps.month ?? 0
                let d = comps.day ?? 0
                let stamp = y * 10000 + m * 100 + d

                if let cached = dayCache[stamp] {
                    key = cached.key
                    title = cached.title
                } else {
                    let formattedKey = String(format: "%04d-%02d-%02d", y, m, d)
                    let formattedTitle: String
                    if stamp == todayStamp {
                        formattedTitle = todayTitle
                    } else if stamp == yesterdayStamp {
                        formattedTitle = yesterdayTitle
                    } else if y == currentYear {
                        formattedTitle = sameYearFormatter.string(from: date)
                    } else {
                        formattedTitle = otherYearFormatter.string(from: date)
                    }
                    dayCache[stamp] = (formattedKey, formattedTitle)
                    key = formattedKey
                    title = formattedTitle
                }
            } else {
                key = "unknown"
                title = unknownTitle
            }

            if grouped[key] == nil {
                orderedKeys.append(key)
                titles[key] = title
            }
            grouped[key, default: []].append(item)
        }

        return orderedKeys.compactMap { key in
            guard let sectionItems = grouped[key], let title = titles[key] else { return nil }
            return GalleryDateSection(key: key, title: title, items: sectionItems)
        }
    }
}

/// Clean Apple Photos-style shooting-date section header shared by Transfer & Albums grids.
@MainActor
public final class GalleryDateHeaderView: UICollectionReusableView {
    public static let reuseIdentifier = "GalleryDateHeaderView"

    private var onActionTapped: (() -> Void)?

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 17, weight: .bold)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let countLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        l.textColor = .secondaryLabel
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let actionButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 0)
        cfg.baseForegroundColor = .systemBlue
        let b = UIButton(configuration: cfg)
        b.isHidden = true
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(titleLabel)
        addSubview(countLabel)
        addSubview(actionButton)

        actionButton.addTarget(self, action: #selector(didTapAction), for: .touchUpInside)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            countLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            actionButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: actionButton.leadingAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        onActionTapped = nil
        actionButton.isHidden = true
        countLabel.isHidden = false
    }

    public func configure(
        title: String,
        count: Int,
        selectionActionTitle: String? = nil,
        onSelectionAction: (() -> Void)? = nil
    ) {
        titleLabel.text = title
        onActionTapped = onSelectionAction

        if let actionTitle = selectionActionTitle, onSelectionAction != nil {
            countLabel.isHidden = true
            actionButton.isHidden = false
            var cfg = actionButton.configuration ?? .plain()
            var attr = AttributedString(actionTitle)
            attr.font = .systemFont(ofSize: 13.5, weight: .semibold)
            cfg.attributedTitle = attr
            actionButton.configuration = cfg
        } else {
            actionButton.isHidden = true
            countLabel.isHidden = false
            countLabel.text = L10n.tr("grid.section.items_count", count)
        }
    }

    @objc private func didTapAction() {
        onActionTapped?()
    }
}

// MARK: - Native Navigation Bar Title + Subtitle Helper (iOS 26 Native, iOS 17-18 Fallback)

@MainActor
public final class NavigationSubtitleFallbackView: UIView {
    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 15.5, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    private let subtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func update(title: String, subtitle: String?, lightOnDark: Bool = false) {
        titleLabel.text = title
        titleLabel.textColor = lightOnDark ? .white : .label
        subtitleLabel.text = subtitle
        subtitleLabel.textColor = lightOnDark ? UIColor.white.withAlphaComponent(0.68) : .secondaryLabel
        subtitleLabel.isHidden = (subtitle?.isEmpty ?? true)
    }
}

@MainActor
public extension UINavigationItem {
    /// Uses genuine iOS 26 `navigationItem.subtitle` when built/running on iOS 26+,
    /// falling back to a minimal 2-line native title view on iOS 17–18.
    func setAdaptiveTitle(
        _ titleText: String,
        subtitle subtitleText: String?,
        fallbackView: NavigationSubtitleFallbackView,
        lightOnDark: Bool = false
    ) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.titleView = nil
            self.title = titleText
            self.subtitle = subtitleText
            return
        }
        #endif
        self.title = titleText
        fallbackView.update(title: titleText, subtitle: subtitleText, lightOnDark: lightOnDark)
        if self.titleView !== fallbackView {
            self.titleView = fallbackView
        }
    }
}

// MARK: - Reusable Native .medium() Info / Help / EXIF Inspector Sheet

public struct InfoSheetSection: Sendable {
    public enum Row: Sendable {
        case guide(icon: String, tintName: String, title: String, detail: String)
        case keyValue(label: String, value: String, monospaced: Bool = false)
        case chips([String])
    }

    public let title: String?
    public let rows: [Row]

    public init(title: String? = nil, rows: [Row]) {
        self.title = title
        self.rows = rows
    }
}

@MainActor
public final class InfoSheetViewController: UIViewController {
    private static let sheetWashColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.72)
            : UIColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 0.74)
    }

    private static let cardFillColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.16, blue: 0.19, alpha: 0.88)
            : UIColor(white: 1.0, alpha: 0.88)
    }

    private static let primaryTextColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white
            : UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1.0)
    }

    private static let secondaryTextColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.80, alpha: 0.88)
            : UIColor(red: 0.24, green: 0.24, blue: 0.29, alpha: 0.90)
    }

    private static let headerTextColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.84, alpha: 0.92)
            : UIColor(red: 0.20, green: 0.20, blue: 0.25, alpha: 0.92)
    }

    private static let pillFillColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.13)
            : UIColor(red: 0.10, green: 0.11, blue: 0.16, alpha: 0.085)
    }

    private static let separatorLineColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.12)
            : UIColor.black.withAlphaComponent(0.09)
    }

    private let sheetTitle: String
    private let sections: [InfoSheetSection]
    private let followsWindowStyle: Bool
    private var cardViews: [UIView] = []
    private var windowTraitRegistration: (any UITraitChangeRegistration)?

    private let backdropWashView: UIView = {
        let v = UIView()
        v.backgroundColor = InfoSheetViewController.sheetWashColor
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.backgroundColor = .clear
        sv.alwaysBounceVertical = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let stackView: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 18
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    public init(title: String, sections: [InfoSheetSection], followsWindowStyle: Bool = true) {
        self.sheetTitle = title
        self.sections = sections
        self.followsWindowStyle = followsWindowStyle
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = sheetTitle
        view.backgroundColor = .clear

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(didTapDone)
        )

        view.addSubview(backdropWashView)
        view.addSubview(scrollView)
        scrollView.addSubview(stackView)

        NSLayoutConstraint.activate([
            backdropWashView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropWashView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropWashView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropWashView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16)
        ])

        renderSections()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: InfoSheetViewController, _) in
            self.updateCardBorders()
        }
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncWithWindowInterfaceStyleIfNeeded()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncWithWindowInterfaceStyleIfNeeded()
        if followsWindowStyle && windowTraitRegistration == nil {
            windowTraitRegistration = view.window?.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIWindow, _) in
                self?.syncWithWindowInterfaceStyleIfNeeded()
            }
        }
    }

    private func syncWithWindowInterfaceStyleIfNeeded() {
        guard followsWindowStyle else { return }
        let winStyle = view.window?.traitCollection.userInterfaceStyle ?? .unspecified
        if winStyle != .unspecified {
            overrideUserInterfaceStyle = winStyle
            navigationController?.overrideUserInterfaceStyle = winStyle
        }
    }

    private func updateCardBorders() {
        let borderColor = (traitCollection.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.07)).cgColor
        for card in cardViews {
            card.layer.borderColor = borderColor
        }
    }

    @objc private func didTapDone() {
        dismiss(animated: true)
    }

    private func renderSections() {
        for section in sections where !section.rows.isEmpty {
            let sectionStack = UIStackView()
            sectionStack.axis = .vertical
            sectionStack.spacing = 8

            if let header = section.title, !header.isEmpty {
                let headerLabel = UILabel()
                headerLabel.text = header
                headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
                headerLabel.textColor = Self.headerTextColor
                let headerWrap = UIView()
                headerLabel.translatesAutoresizingMaskIntoConstraints = false
                headerWrap.addSubview(headerLabel)
                NSLayoutConstraint.activate([
                    headerLabel.topAnchor.constraint(equalTo: headerWrap.topAnchor),
                    headerLabel.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
                    headerLabel.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 12),
                    headerLabel.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor, constant: -12)
                ])
                sectionStack.addArrangedSubview(headerWrap)
            }

            let card = UIView()
            card.backgroundColor = Self.cardFillColor
            card.layer.cornerRadius = LumixTheme.cardCornerRadius
            card.layer.cornerCurve = .continuous
            card.layer.borderWidth = 0.5
            cardViews.append(card)

            let rowsStack = UIStackView()
            rowsStack.axis = .vertical
            rowsStack.spacing = 0
            rowsStack.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(rowsStack)

            NSLayoutConstraint.activate([
                rowsStack.topAnchor.constraint(equalTo: card.topAnchor),
                rowsStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
                rowsStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                rowsStack.trailingAnchor.constraint(equalTo: card.trailingAnchor)
            ])

            for (idx, row) in section.rows.enumerated() {
                rowsStack.addArrangedSubview(makeRowView(row))
                if idx < section.rows.count - 1 {
                    rowsStack.addArrangedSubview(makeSeparator())
                }
            }

            sectionStack.addArrangedSubview(card)
            stackView.addArrangedSubview(sectionStack)
        }
        updateCardBorders()
    }

    private func makeRowView(_ row: InfoSheetSection.Row) -> UIView {
        switch row {
        case .guide(let icon, let tintName, let title, let detail):
            let container = UIView()
            let tint = resolveTint(tintName)
            let iconView = UIImageView(image: LumixTheme.settingsIcon(systemName: icon, backgroundColor: tint, size: 30))
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.widthAnchor.constraint(equalToConstant: 30).isActive = true
            iconView.heightAnchor.constraint(equalToConstant: 30).isActive = true

            let titleLabel = UILabel()
            titleLabel.text = title
            titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            titleLabel.textColor = Self.primaryTextColor
            titleLabel.numberOfLines = 0

            let detailLabel = UILabel()
            detailLabel.text = detail
            detailLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
            detailLabel.textColor = Self.secondaryTextColor
            detailLabel.numberOfLines = 0

            let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
            textStack.axis = .vertical
            textStack.spacing = 3
            textStack.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(iconView)
            container.addSubview(textStack)
            NSLayoutConstraint.activate([
                iconView.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
                iconView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                textStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 13),
                textStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -13),
                textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
                textStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14)
            ])
            return container

        case .keyValue(let label, let value, let monospaced):
            let container = UIView()
            let keyLabel = UILabel()
            keyLabel.text = label
            keyLabel.font = .systemFont(ofSize: 14.5, weight: .regular)
            keyLabel.textColor = Self.secondaryTextColor
            keyLabel.setContentHuggingPriority(.required, for: .horizontal)
            keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            let valLabel = UILabel()
            valLabel.text = value
            valLabel.font = monospaced
                ? .monospacedDigitSystemFont(ofSize: 14.5, weight: .medium)
                : .systemFont(ofSize: 14.5, weight: .medium)
            valLabel.textColor = Self.primaryTextColor
            valLabel.textAlignment = .right
            valLabel.numberOfLines = 0

            let hStack = UIStackView(arrangedSubviews: [keyLabel, valLabel])
            hStack.axis = .horizontal
            hStack.alignment = .top
            hStack.spacing = 12
            hStack.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(hStack)
            NSLayoutConstraint.activate([
                hStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
                hStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
                hStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
                hStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16)
            ])
            return container

        case .chips(let values):
            let container = UIView()
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 8
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            for chipText in values {
                // Keep UILabel.backgroundColor = .clear inside a UIView pill so iOS 26 Liquid Glass
                // sheets never trigger vibrant UILabel backing compositing (solid white fill bug).
                let pill = UIView()
                pill.backgroundColor = Self.pillFillColor
                pill.layer.cornerRadius = 10
                pill.layer.cornerCurve = .continuous
                pill.clipsToBounds = true
                pill.heightAnchor.constraint(equalToConstant: 36).isActive = true

                let chip = UILabel()
                chip.text = chipText
                chip.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
                chip.textColor = Self.primaryTextColor
                chip.textAlignment = .center
                chip.backgroundColor = .clear
                chip.adjustsFontSizeToFitWidth = true
                chip.minimumScaleFactor = 0.78
                chip.translatesAutoresizingMaskIntoConstraints = false

                pill.addSubview(chip)
                NSLayoutConstraint.activate([
                    chip.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
                    chip.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
                    chip.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
                ])
                rowStack.addArrangedSubview(pill)
            }

            container.addSubview(rowStack)
            NSLayoutConstraint.activate([
                rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
                rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
                rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12)
            ])
            return container
        }
    }

    private func makeSeparator() -> UIView {
        let wrap = UIView()
        let line = UIView()
        line.backgroundColor = Self.separatorLineColor
        line.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(line)
        let scale = max(1.0, traitCollection.displayScale)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: wrap.topAnchor),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 16),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1.0 / scale)
        ])
        return wrap
    }

    private func resolveTint(_ name: String) -> UIColor {
        switch name {
        case "blue": return .systemBlue
        case "green": return .systemGreen
        case "orange": return .systemOrange
        case "indigo": return .systemIndigo
        case "red": return .systemRed
        case "purple": return .systemPurple
        case "teal": return .systemTeal
        default: return .systemGray
        }
    }

    /// Presents the sheet modally with native `.medium()` + `.large()` detents and grabber.
    public static func present(
        from presenter: UIViewController,
        title: String,
        sections: [InfoSheetSection],
        darkStyle: Bool = false
    ) {
        let contentVC = InfoSheetViewController(title: title, sections: sections, followsWindowStyle: !darkStyle)
        let nav = UINavigationController(rootViewController: contentVC)

        let targetStyle: UIUserInterfaceStyle
        if darkStyle {
            targetStyle = .dark
        } else if let winStyle = presenter.view.window?.traitCollection.userInterfaceStyle,
                  winStyle != .unspecified {
            targetStyle = winStyle
        } else {
            let sceneStyle = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .map(\.traitCollection.userInterfaceStyle)
                .first { $0 != .unspecified }
            targetStyle = sceneStyle ?? .unspecified
        }

        if targetStyle != .unspecified {
            contentVC.overrideUserInterfaceStyle = targetStyle
            nav.overrideUserInterfaceStyle = targetStyle
        }
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
        presenter.present(nav, animated: true)
    }
}

// MARK: - Shared Connection Help Sheet Content

@MainActor
public enum ConnectionHelpSheets {
    public static func wifiSections(isBLEMode: Bool, configuredHost: String) -> [InfoSheetSection] {
        if isBLEMode {
            return [
                InfoSheetSection(title: L10n.tr("help.wifi.ble.sec_pair"), rows: [
                    .guide(
                        icon: "camera.fill",
                        tintName: "blue",
                        title: L10n.tr("help.wifi.ble.step1_title"),
                        detail: L10n.tr("help.wifi.ble.step1_detail")
                    ),
                    .guide(
                        icon: "hand.tap.fill",
                        tintName: "green",
                        title: L10n.tr("help.wifi.ble.step2_title"),
                        detail: L10n.tr("help.wifi.ble.step2_detail")
                    )
                ]),
                InfoSheetSection(title: L10n.tr("help.wifi.ble.sec_daily"), rows: [
                    .guide(
                        icon: "key.fill",
                        tintName: "indigo",
                        title: L10n.tr("help.wifi.ble.daily1_title"),
                        detail: L10n.tr("help.wifi.ble.daily1_detail")
                    ),
                    .guide(
                        icon: "wifi",
                        tintName: "teal",
                        title: L10n.tr("help.wifi.ble.daily2_title"),
                        detail: L10n.tr("help.wifi.ble.daily2_detail")
                    )
                ]),
                InfoSheetSection(title: L10n.tr("help.wifi.ble.sec_trouble"), rows: [
                    .guide(
                        icon: "exclamationmark.triangle.fill",
                        tintName: "orange",
                        title: L10n.tr("help.wifi.ble.trouble_title"),
                        detail: L10n.tr("help.wifi.ble.trouble_detail")
                    )
                ])
            ]
        } else {
            return [
                InfoSheetSection(title: L10n.tr("help.wifi.manual.sec"), rows: [
                    .guide(
                        icon: "camera.fill",
                        tintName: "blue",
                        title: L10n.tr("help.wifi.manual.step1_title"),
                        detail: L10n.tr("help.wifi.manual.step1_detail")
                    ),
                    .guide(
                        icon: "wifi",
                        tintName: "green",
                        title: L10n.tr("help.wifi.manual.step2_title"),
                        detail: L10n.tr("help.wifi.manual.step2_detail")
                    ),
                    .guide(
                        icon: "bolt.fill",
                        tintName: "indigo",
                        title: L10n.tr("help.wifi.manual.step3_title"),
                        detail: L10n.tr("help.wifi.manual.step3_detail", configuredHost)
                    )
                ])
            ]
        }
    }

    public static func usbSections() -> [InfoSheetSection] {
        [
            InfoSheetSection(title: L10n.tr("help.usb.sec_required"), rows: [
                .guide(
                    icon: "bolt.slash.fill",
                    tintName: "orange",
                    title: L10n.tr("help.usb.power_title"),
                    detail: L10n.tr("help.usb.power_detail")
                ),
                .guide(
                    icon: "externaldrive.fill",
                    tintName: "blue",
                    title: L10n.tr("help.usb.mode_title"),
                    detail: L10n.tr("help.usb.mode_detail")
                )
            ]),
            InfoSheetSection(title: L10n.tr("help.usb.sec_speed"), rows: [
                .guide(
                    icon: "cable.connector",
                    tintName: "indigo",
                    title: L10n.tr("help.usb.speed_title"),
                    detail: L10n.tr("help.usb.speed_detail")
                )
            ])
        ]
    }
}

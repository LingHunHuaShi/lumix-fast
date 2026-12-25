import UIKit

/// Crisp edge-to-edge Apple Photos-style gallery cell for connected cameras:
/// - Sharp corners (`cornerRadius = 0`), supports both Square (`aspectFill`) and Aspect-Fit (`aspectFit`) grids.
/// - Restrained dark translucent corner badges (`RAW` / `RAW+J` top-right, `▶ 0:15` video badge bottom-right).
/// - Zero badge clutter on plain JPEGs; hides text badges automatically in 8-column overview mode.
/// - Clean Apple Photos selection wash (no thick blue border) + compact bottom-right checkmark.
@MainActor
public final class PhotoGridCell: UICollectionViewCell {
    public static let reuseIdentifier = "PhotoGridCell"

    private static let shimmerReferenceTime: CFTimeInterval = CACurrentMediaTime()

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = .secondarySystemFill
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let shimmerContainerView: UIView = {
        let v = UIView()
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let shimmerLayer: CAGradientLayer = {
        let layer = CAGradientLayer()
        layer.startPoint = CGPoint(x: 0.0, y: 0.15)
        layer.endPoint = CGPoint(x: 1.0, y: 0.85)
        layer.locations = [0.0, 0.5, 1.0]
        return layer
    }()

    private var isShimmerActive = false

    /// Top-right restrained dark badge (`RAW` / `RAW+J`, or compact video badge during selection mode).
    private let topRightBadge: UIView = {
        let v = UIView()
        v.backgroundColor = LumixTheme.mediaBadgeBackground
        v.layer.cornerRadius = 4
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let topRightBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    /// Bottom-right dark translucent video duration badge (`▶ 0:15` / `▶ 视频`).
    private let videoBadge: UIView = {
        let v = UIView()
        v.backgroundColor = LumixTheme.mediaBadgeBackground
        v.layer.cornerRadius = 4
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let videoBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    /// Top-left imported checkmark (normal density).
    private let importedIconView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        let iv = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: config))
        iv.tintColor = .systemGreen
        iv.backgroundColor = UIColor.white.withAlphaComponent(0.92)
        iv.layer.cornerRadius = 8
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    /// Compact top-left green dot for 8-column contact-sheet mode.
    private let importedCompactDot: UIView = {
        let v = UIView()
        v.backgroundColor = .systemGreen
        v.layer.cornerRadius = 3.5
        v.layer.borderColor = UIColor.white.withAlphaComponent(0.88).cgColor
        v.layer.borderWidth = 1
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let selectionDimView: UIView = {
        let v = UIView()
        v.backgroundColor = LumixTheme.selectionWashColor
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let selectionBadgeView: UIImageView = {
        let iv = UIImageView()
        iv.tintColor = .systemBlue
        iv.backgroundColor = .white
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let unselectedRingView: UIImageView = {
        let iv = UIImageView()
        iv.tintColor = UIColor.white.withAlphaComponent(0.90)
        iv.layer.shadowColor = UIColor.black.cgColor
        iv.layer.shadowOpacity = 0.45
        iv.layer.shadowRadius = 2
        iv.layer.shadowOffset = .zero
        iv.isHidden = true
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private var selectionWidthConstraint: NSLayoutConstraint!
    private var selectionHeightConstraint: NSLayoutConstraint!
    private var unselectedWidthConstraint: NSLayoutConstraint!
    private var unselectedHeightConstraint: NSLayoutConstraint!
    private var currentCompactSelection = false

    private var representedItemID: String?
    private var loadTask: Task<Void, Never>?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemFill
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        shimmerContainerView.layer.addSublayer(shimmerLayer)
        contentView.addSubview(shimmerContainerView)
        contentView.addSubview(topRightBadge)
        topRightBadge.addSubview(topRightBadgeLabel)
        contentView.addSubview(videoBadge)
        videoBadge.addSubview(videoBadgeLabel)
        contentView.addSubview(importedIconView)
        contentView.addSubview(importedCompactDot)
        contentView.addSubview(selectionDimView)
        contentView.addSubview(unselectedRingView)
        contentView.addSubview(selectionBadgeView)

        selectionWidthConstraint = selectionBadgeView.widthAnchor.constraint(equalToConstant: 22)
        selectionHeightConstraint = selectionBadgeView.heightAnchor.constraint(equalToConstant: 22)
        unselectedWidthConstraint = unselectedRingView.widthAnchor.constraint(equalToConstant: 22)
        unselectedHeightConstraint = unselectedRingView.heightAnchor.constraint(equalToConstant: 22)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            shimmerContainerView.topAnchor.constraint(equalTo: contentView.topAnchor),
            shimmerContainerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            shimmerContainerView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            shimmerContainerView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            topRightBadge.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            topRightBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            topRightBadge.heightAnchor.constraint(equalToConstant: 16),

            topRightBadgeLabel.topAnchor.constraint(equalTo: topRightBadge.topAnchor),
            topRightBadgeLabel.bottomAnchor.constraint(equalTo: topRightBadge.bottomAnchor),
            topRightBadgeLabel.leadingAnchor.constraint(equalTo: topRightBadge.leadingAnchor, constant: 4.5),
            topRightBadgeLabel.trailingAnchor.constraint(equalTo: topRightBadge.trailingAnchor, constant: -4.5),

            videoBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            videoBadge.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            videoBadge.heightAnchor.constraint(equalToConstant: 16),

            videoBadgeLabel.topAnchor.constraint(equalTo: videoBadge.topAnchor),
            videoBadgeLabel.bottomAnchor.constraint(equalTo: videoBadge.bottomAnchor),
            videoBadgeLabel.leadingAnchor.constraint(equalTo: videoBadge.leadingAnchor, constant: 4.5),
            videoBadgeLabel.trailingAnchor.constraint(equalTo: videoBadge.trailingAnchor, constant: -4.5),

            importedIconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            importedIconView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            importedIconView.widthAnchor.constraint(equalToConstant: 16),
            importedIconView.heightAnchor.constraint(equalToConstant: 16),

            importedCompactDot.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 3),
            importedCompactDot.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 3),
            importedCompactDot.widthAnchor.constraint(equalToConstant: 7),
            importedCompactDot.heightAnchor.constraint(equalToConstant: 7),

            selectionDimView.topAnchor.constraint(equalTo: contentView.topAnchor),
            selectionDimView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            selectionDimView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            selectionDimView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            selectionBadgeView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            selectionBadgeView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            selectionWidthConstraint,
            selectionHeightConstraint,

            unselectedRingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            unselectedRingView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            unselectedWidthConstraint,
            unselectedHeightConstraint
        ])

        updateShimmerColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: PhotoGridCell, _) in
            self.updateShimmerColors()
        }
        applySelectionMetrics(compact: false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = contentView.bounds
        CATransaction.commit()
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        cancelPendingLoad()
        setLoadingAnimationActive(false)
        representedItemID = nil
        imageView.image = nil
        topRightBadge.isHidden = true
        videoBadge.isHidden = true
        importedIconView.isHidden = true
        importedCompactDot.isHidden = true
        selectionDimView.isHidden = true
        selectionBadgeView.isHidden = true
        unselectedRingView.isHidden = true
    }

    public func cancelPendingLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    public func configureAsPlaceholder(aspectMode: GalleryAspectMode = .square) {
        cancelPendingLoad()
        representedItemID = nil
        imageView.image = nil
        switch aspectMode {
        case .square:
            imageView.backgroundColor = .secondarySystemFill
            contentView.backgroundColor = .secondarySystemFill
        case .aspectFit:
            imageView.backgroundColor = .secondarySystemBackground
            contentView.backgroundColor = .secondarySystemBackground
        }
        topRightBadge.isHidden = true
        videoBadge.isHidden = true
        importedIconView.isHidden = true
        importedCompactDot.isHidden = true
        selectionDimView.isHidden = true
        selectionBadgeView.isHidden = true
        unselectedRingView.isHidden = true
        setLoadingAnimationActive(true)
    }

    private func updateShimmerColors() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        let highlight = UIColor.white.withAlphaComponent(isDark ? 0.09 : 0.24).cgColor
        let clear = UIColor.white.withAlphaComponent(0.0).cgColor
        shimmerLayer.colors = [clear, highlight, clear]
    }

    private func setLoadingAnimationActive(_ active: Bool) {
        guard isShimmerActive != active else {
            if active && shimmerLayer.animation(forKey: "shimmer") == nil {
                addShimmerAnimation()
            }
            return
        }
        isShimmerActive = active
        if active {
            shimmerContainerView.isHidden = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shimmerLayer.frame = contentView.bounds
            CATransaction.commit()
            addShimmerAnimation()
        } else {
            shimmerLayer.removeAnimation(forKey: "shimmer")
            shimmerContainerView.isHidden = true
        }
    }

    private func addShimmerAnimation() {
        let duration: CFTimeInterval = 1.35
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = [-0.6, -0.3, 0.0]
        anim.toValue = [1.0, 1.3, 1.6]
        anim.duration = duration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        let elapsed = CACurrentMediaTime() - Self.shimmerReferenceTime
        let phase = elapsed.truncatingRemainder(dividingBy: duration)
        anim.beginTime = shimmerLayer.convertTime(CACurrentMediaTime(), from: nil) - phase
        shimmerLayer.add(anim, forKey: "shimmer")
    }

    public func configure(
        with item: CameraPhotoItem,
        isImported: Bool,
        isSelectionMode: Bool,
        isItemSelected: Bool,
        aspectMode: GalleryAspectMode = .square,
        showsCornerBadges: Bool = true,
        compactSelection: Bool = false,
        preferPreviewImage: Bool = false,
        deferRemoteFetch: Bool = false,
        source: (any CameraPhotoSource)?
    ) {
        let isSameItem = (representedItemID == item.id)
        representedItemID = item.id

        // Aspect mode (Square full-bleed vs Original aspect ratio)
        switch aspectMode {
        case .square:
            imageView.contentMode = .scaleAspectFill
            imageView.backgroundColor = .secondarySystemFill
            contentView.backgroundColor = .secondarySystemFill
        case .aspectFit:
            imageView.contentMode = .scaleAspectFit
            imageView.backgroundColor = .secondarySystemBackground
            contentView.backgroundColor = .secondarySystemBackground
        }

        if currentCompactSelection != compactSelection {
            applySelectionMetrics(compact: compactSelection)
        }

        // Restrained corner badges (zero badges on plain JPEG, hidden at 8-column overview)
        if showsCornerBadges {
            if let badgeText = item.format.gridBadgeText {
                topRightBadgeLabel.text = badgeText
                topRightBadge.isHidden = false
                videoBadge.isHidden = true
            } else if item.format == .video {
                let videoText = item.durationText.map { "▶ \($0)" } ?? "▶ \(L10n.tr("filter.video"))"
                if isSelectionMode {
                    topRightBadgeLabel.text = videoText
                    topRightBadge.isHidden = false
                    videoBadge.isHidden = true
                } else {
                    topRightBadge.isHidden = true
                    videoBadgeLabel.text = videoText
                    videoBadge.isHidden = false
                }
            } else {
                topRightBadge.isHidden = true
                videoBadge.isHidden = true
            }
        } else {
            topRightBadge.isHidden = true
            videoBadge.isHidden = true
        }

        importedIconView.isHidden = !(isImported && !compactSelection)
        importedCompactDot.isHidden = !(isImported && compactSelection)

        selectionDimView.isHidden = !isItemSelected
        selectionBadgeView.isHidden = !isItemSelected
        unselectedRingView.isHidden = !(isSelectionMode && !isItemSelected)

        let previewKey = "lrg-\(item.dedupKey)"
        let cacheKey = thumbnailCacheKey(for: item)

        // If zoomed to single-column large view and preview is already in RAM, use it immediately
        if preferPreviewImage, let cachedLarge = ImageThumbnailCache.shared.memoryImage(forKey: previewKey) {
            loadTask?.cancel()
            loadTask = nil
            setLoadingAnimationActive(false)
            imageView.image = cachedLarge
            return
        }

        // Fast path 1 (0ms MainActor): RAM list thumbnail hit
        if let cached = ImageThumbnailCache.shared.memoryImage(forKey: cacheKey) {
            loadTask?.cancel()
            loadTask = nil
            setLoadingAnimationActive(false)
            imageView.image = cached
            return
        }

        let hasActiveLoad = (loadTask != nil && !(loadTask?.isCancelled ?? true))
        if isSameItem && (imageView.image != nil || hasActiveLoad) {
            setLoadingAnimationActive(imageView.image == nil && hasActiveLoad)
            return
        }

        imageView.image = nil
        loadTask?.cancel()
        loadTask = nil
        guard let source else {
            setLoadingAnimationActive(false)
            return
        }

        setLoadingAnimationActive(true)
        let targetID = item.id
        let dedupKey = item.dedupKey
        loadTask = Task(priority: .userInitiated) { [weak self] in
            if let diskImage = await ImageThumbnailCache.shared.loadDiskListThumbnail(
                forDedupKey: dedupKey,
                memoryKey: cacheKey
            ) {
                guard !Task.isCancelled, let self, self.representedItemID == targetID else { return }
                self.setLoadingAnimationActive(false)
                self.imageView.image = diskImage
                self.loadTask = nil
                return
            }

            if deferRemoteFetch {
                if let self, self.representedItemID == targetID {
                    self.setLoadingAnimationActive(false)
                    self.loadTask = nil
                }
                return
            }

            do {
                let image = try await source.loadThumbnailImage(for: item, highPriority: true)
                guard !Task.isCancelled else { return }
                ImageThumbnailCache.shared.storeListThumbnail(
                    image: image,
                    memoryKey: cacheKey,
                    dedupKey: dedupKey
                )
                guard let self, self.representedItemID == targetID else { return }
                self.setLoadingAnimationActive(false)
                self.loadTask = nil
                UIView.transition(
                    with: self.imageView,
                    duration: 0.14,
                    options: [.transitionCrossDissolve, .allowUserInteraction]
                ) {
                    self.imageView.image = image
                }
            } catch {
                if let self, self.representedItemID == targetID {
                    self.setLoadingAnimationActive(false)
                    self.loadTask = nil
                }
            }
        }
    }

    private func applySelectionMetrics(compact: Bool) {
        currentCompactSelection = compact
        let size: CGFloat = compact ? 15 : 22
        let pointSize: CGFloat = compact ? 13 : 19

        selectionWidthConstraint.constant = size
        selectionHeightConstraint.constant = size
        unselectedWidthConstraint.constant = size
        unselectedHeightConstraint.constant = size

        selectionBadgeView.layer.cornerRadius = size / 2
        selectionBadgeView.image = UIImage(
            systemName: "checkmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        )
        unselectedRingView.image = UIImage(
            systemName: "circle",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        )
    }

    private func thumbnailCacheKey(for item: CameraPhotoItem) -> String {
        "tn-\(item.dedupKey)"
    }
}

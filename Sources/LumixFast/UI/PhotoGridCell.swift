import UIKit

/// Minimalist Liquid Glass UIKit gallery cell showing upright thumbnail (RAM -> Disk LRU -> Camera),
/// translucent glass media badge (`RAW`, `RAW+J`, `JPG`), imported badge, and crisp selection halo.
@MainActor
public final class PhotoGridCell: UICollectionViewCell {
    public static let reuseIdentifier = "PhotoGridCell"

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.35)
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let badgeGlass: UIVisualEffectView = {
        let v = UIVisualEffectView(effect: LiquidGlassFactory.makeVisualEffect(tone: .darkClear, interactive: false))
        v.layer.cornerRadius = 8
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let badgeTintOverlay: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let formatBadge: UILabel = {
        let label = UILabel()
        label.font = .monospacedSystemFont(ofSize: 9.5, weight: .bold)
        label.textColor = .white
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private let importedIconView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 14, weight: .bold)
        let iv = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: config))
        iv.tintColor = .systemGreen
        iv.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        iv.layer.cornerRadius = 9
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let selectionDimView: UIView = {
        let view = UIView()
        view.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.18)
        view.layer.borderColor = UIColor.systemBlue.cgColor
        view.layer.borderWidth = 2.5
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private let selectionBadgeView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: config))
        iv.tintColor = .systemBlue
        iv.backgroundColor = .white
        iv.layer.cornerRadius = 11
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let unselectedRingView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
        let iv = UIImageView(image: UIImage(systemName: "circle", withConfiguration: config))
        iv.tintColor = UIColor.white.withAlphaComponent(0.92)
        iv.layer.shadowColor = UIColor.black.cgColor
        iv.layer.shadowOpacity = 0.4
        iv.layer.shadowRadius = 2
        iv.layer.shadowOffset = .zero
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private var representedItemID: String?
    private var loadTask: Task<Void, Never>?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.28)
        contentView.layer.cornerRadius = 10
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        contentView.addSubview(badgeGlass)
        badgeGlass.contentView.addSubview(badgeTintOverlay)
        badgeGlass.contentView.addSubview(formatBadge)
        contentView.addSubview(importedIconView)
        contentView.addSubview(selectionDimView)
        contentView.addSubview(unselectedRingView)
        contentView.addSubview(selectionBadgeView)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            badgeGlass.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            badgeGlass.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            badgeGlass.heightAnchor.constraint(equalToConstant: 17),

            badgeTintOverlay.topAnchor.constraint(equalTo: badgeGlass.contentView.topAnchor),
            badgeTintOverlay.leadingAnchor.constraint(equalTo: badgeGlass.contentView.leadingAnchor),
            badgeTintOverlay.trailingAnchor.constraint(equalTo: badgeGlass.contentView.trailingAnchor),
            badgeTintOverlay.bottomAnchor.constraint(equalTo: badgeGlass.contentView.bottomAnchor),

            formatBadge.topAnchor.constraint(equalTo: badgeGlass.contentView.topAnchor),
            formatBadge.bottomAnchor.constraint(equalTo: badgeGlass.contentView.bottomAnchor),
            formatBadge.leadingAnchor.constraint(equalTo: badgeGlass.contentView.leadingAnchor, constant: 5),
            formatBadge.trailingAnchor.constraint(equalTo: badgeGlass.contentView.trailingAnchor, constant: -5),

            importedIconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            importedIconView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            importedIconView.widthAnchor.constraint(equalToConstant: 18),
            importedIconView.heightAnchor.constraint(equalToConstant: 18),

            selectionDimView.topAnchor.constraint(equalTo: contentView.topAnchor),
            selectionDimView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            selectionDimView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            selectionDimView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            selectionBadgeView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            selectionBadgeView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            selectionBadgeView.widthAnchor.constraint(equalToConstant: 22),
            selectionBadgeView.heightAnchor.constraint(equalToConstant: 22),

            unselectedRingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            unselectedRingView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            unselectedRingView.widthAnchor.constraint(equalToConstant: 22),
            unselectedRingView.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        representedItemID = nil
        imageView.image = nil
        selectionDimView.isHidden = true
        selectionBadgeView.isHidden = true
        unselectedRingView.isHidden = true
        importedIconView.isHidden = true
    }

    public func configure(
        with item: CameraPhotoItem,
        isImported: Bool,
        isSelectionMode: Bool,
        isItemSelected: Bool,
        source: (any CameraPhotoSource)?
    ) {
        representedItemID = item.id

        formatBadge.text = item.format.badgeText
        switch item.format {
        case .raw:
            badgeTintOverlay.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.58)
        case .rawPlusJpg:
            badgeTintOverlay.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.58)
        case .jpg:
            badgeTintOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.32)
        case .video:
            badgeTintOverlay.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.58)
        }

        importedIconView.isHidden = !isImported
        selectionDimView.isHidden = !isItemSelected
        selectionBadgeView.isHidden = !isItemSelected
        unselectedRingView.isHidden = !(isSelectionMode && !isItemSelected)

        let cacheKey = thumbnailCacheKey(for: item)
        // Fast path 1 (0ms MainActor): RAM cache hit
        if let cached = ImageThumbnailCache.shared.memoryImage(forKey: cacheKey) {
            loadTask?.cancel()
            loadTask = nil
            imageView.image = cached
            return
        }

        imageView.image = nil
        loadTask?.cancel()
        guard let source else { return }

        let targetID = item.id
        let dedupKey = item.dedupKey
        loadTask = Task { [weak self] in
            // Fast path 2 (~1ms local flash, ZERO camera Wi-Fi/USB I/O): Disk LRU cache of small list thumbs
            if let diskImage = await ImageThumbnailCache.shared.loadDiskListThumbnail(
                forDedupKey: dedupKey,
                memoryKey: cacheKey
            ) {
                guard !Task.isCancelled, let self, self.representedItemID == targetID else { return }
                self.imageView.image = diskImage
                return
            }

            // Slow path: fetch Tier 1 list thumbnail from camera, then store compact upright JPEG in RAM + Disk LRU
            do {
                let image = try await source.loadThumbnailImage(for: item, highPriority: true)
                guard !Task.isCancelled else { return }
                ImageThumbnailCache.shared.storeListThumbnail(
                    image: image,
                    memoryKey: cacheKey,
                    dedupKey: dedupKey
                )
                guard let self, self.representedItemID == targetID else { return }
                UIView.transition(
                    with: self.imageView,
                    duration: 0.16,
                    options: [.transitionCrossDissolve, .allowUserInteraction]
                ) {
                    self.imageView.image = image
                }
            } catch {
                // Keep placeholder quietly for scrolled-past cells
            }
        }
    }

    private func thumbnailCacheKey(for item: CameraPhotoItem) -> String {
        "tn-\(item.dedupKey)"
    }
}

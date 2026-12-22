import UIKit

/// Crisp UIKit gallery cell showing upright thumbnail (RAM -> Disk LRU -> Camera),
/// high-contrast media badge (`RAW`, `RAW+J`, `JPG`), imported indicator, and selection overlay.
/// Keeps scrolling cells free of live glass effects per Apple's Liquid Glass HIG for 120Hz fluidity.
@MainActor
public final class PhotoGridCell: UICollectionViewCell {
    public static let reuseIdentifier = "PhotoGridCell"

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = .secondarySystemFill
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let badgePill: UIView = {
        let v = UIView()
        v.layer.cornerRadius = 6
        v.layer.cornerCurve = .continuous
        v.layer.borderWidth = 0.5
        v.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        v.clipsToBounds = true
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
        iv.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        iv.layer.cornerRadius = 9
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let selectionDimView: UIView = {
        let view = UIView()
        view.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.20)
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
        iv.layer.shadowOpacity = 0.45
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
        contentView.backgroundColor = .secondarySystemFill
        contentView.layer.cornerRadius = 10
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        contentView.addSubview(badgePill)
        badgePill.addSubview(formatBadge)
        contentView.addSubview(importedIconView)
        contentView.addSubview(selectionDimView)
        contentView.addSubview(unselectedRingView)
        contentView.addSubview(selectionBadgeView)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            badgePill.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            badgePill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            badgePill.heightAnchor.constraint(equalToConstant: 17),

            formatBadge.topAnchor.constraint(equalTo: badgePill.topAnchor),
            formatBadge.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor),
            formatBadge.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 5),
            formatBadge.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -5),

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
        cancelPendingLoad()
        representedItemID = nil
        imageView.image = nil
        selectionDimView.isHidden = true
        selectionBadgeView.isHidden = true
        unselectedRingView.isHidden = true
        importedIconView.isHidden = true
    }

    /// Immediately cancels any in-flight thumbnail request when the cell scrolls out of the viewport,
    /// freeing camera Wi-Fi sockets and USB I/O slots for currently visible cells.
    public func cancelPendingLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    public func configure(
        with item: CameraPhotoItem,
        isImported: Bool,
        isSelectionMode: Bool,
        isItemSelected: Bool,
        source: (any CameraPhotoSource)?
    ) {
        let isSameItem = (representedItemID == item.id)
        representedItemID = item.id

        formatBadge.text = item.format.badgeText
        switch item.format {
        case .raw:
            badgePill.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.88)
        case .rawPlusJpg:
            badgePill.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.88)
        case .jpg:
            badgePill.backgroundColor = UIColor.black.withAlphaComponent(0.66)
        case .video:
            badgePill.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.88)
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

        // If reconfiguring the exact same cell for selection/import state while its image is already shown
        // or actively loading (and not cancelled), avoid flashing blank or spawning a duplicate load task!
        let hasActiveLoad = (loadTask != nil && !(loadTask?.isCancelled ?? true))
        if isSameItem && (imageView.image != nil || hasActiveLoad) {
            return
        }

        imageView.image = nil
        loadTask?.cancel()
        loadTask = nil
        guard let source else { return }

        let targetID = item.id
        let dedupKey = item.dedupKey
        loadTask = Task(priority: .userInitiated) { [weak self] in
            // Fast path 2 (~1ms local flash, ZERO camera Wi-Fi/USB I/O): Disk LRU cache of small list thumbs
            if let diskImage = await ImageThumbnailCache.shared.loadDiskListThumbnail(
                forDedupKey: dedupKey,
                memoryKey: cacheKey
            ) {
                guard !Task.isCancelled, let self, self.representedItemID == targetID else { return }
                self.imageView.image = diskImage
                self.loadTask = nil
                return
            }

            // Slow path: fetch Tier 1 list thumbnail from camera (coalesced & prioritized at `.visibleThumbnail`)
            do {
                let image = try await source.loadThumbnailImage(for: item, highPriority: true)
                guard !Task.isCancelled else { return }
                ImageThumbnailCache.shared.storeListThumbnail(
                    image: image,
                    memoryKey: cacheKey,
                    dedupKey: dedupKey
                )
                guard let self, self.representedItemID == targetID else { return }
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
                    self.loadTask = nil
                }
            }
        }
    }

    private func thumbnailCacheKey(for item: CameraPhotoItem) -> String {
        "tn-\(item.dedupKey)"
    }
}

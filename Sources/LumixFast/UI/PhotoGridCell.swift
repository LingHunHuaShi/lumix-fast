import UIKit

/// Minimalist, sharp UIKit gallery cell showing thumbnail, media format badge (`RAW`, `RAW+J`, `JPG`),
/// imported status checkmark, and crisp selection overlay.
@MainActor
public final class PhotoGridCell: UICollectionViewCell {
    public static let reuseIdentifier = "PhotoGridCell"

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = .secondarySystemBackground
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let formatBadge: UILabel = {
        let label = UILabel()
        label.font = .monospacedSystemFont(ofSize: 9.5, weight: .bold)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.66)
        label.textAlignment = .center
        label.layer.cornerRadius = 4
        label.layer.masksToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private let importedIconView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        let iv = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: config))
        iv.tintColor = .systemGreen
        iv.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        iv.layer.cornerRadius = 9
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let selectionDimView: UIView = {
        let view = UIView()
        view.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.22)
        view.layer.borderColor = UIColor.systemBlue.cgColor
        view.layer.borderWidth = 2.5
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private let selectionBadgeView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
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
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        let iv = UIImageView(image: UIImage(systemName: "circle", withConfiguration: config))
        iv.tintColor = UIColor.white.withAlphaComponent(0.9)
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private var representedItemID: String?
    private var loadTask: Task<Void, Never>?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        contentView.addSubview(formatBadge)
        contentView.addSubview(importedIconView)
        contentView.addSubview(selectionDimView)
        contentView.addSubview(unselectedRingView)
        contentView.addSubview(selectionBadgeView)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            formatBadge.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            formatBadge.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            formatBadge.heightAnchor.constraint(equalToConstant: 16),
            formatBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),

            importedIconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            importedIconView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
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

        formatBadge.text = " \(item.format.badgeText) "
        switch item.format {
        case .raw:
            formatBadge.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.88)
        case .rawPlusJpg:
            formatBadge.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.88)
        case .jpg:
            formatBadge.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        case .video:
            formatBadge.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.88)
        }

        importedIconView.isHidden = !isImported
        selectionDimView.isHidden = !isItemSelected
        selectionBadgeView.isHidden = !isItemSelected
        unselectedRingView.isHidden = !(isSelectionMode && !isItemSelected)

        let cacheKey = thumbnailCacheKey(for: item)
        // Instant RAM-only check on MainActor (zero disk I/O while scrolling!)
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
        loadTask = Task { [weak self] in
            // 1. Check disk cache off MainActor
            if let diskImage = await ImageThumbnailCache.shared.cachedImageAsync(forKey: cacheKey) {
                guard !Task.isCancelled, let self, self.representedItemID == targetID else { return }
                self.imageView.image = diskImage
                return
            }

            // 2. Fetch lightweight thumbnail (DT*.JPG / EXIF thumb) & decode strictly off MainActor
            do {
                let data = try await source.loadThumbnailData(for: item)
                guard !Task.isCancelled else { return }
                let image = await Task.detached(priority: .userInitiated) {
                    let decoded = ImageThumbnailCache.decodeImage(from: data, maxPixelSize: 360)
                    if let decoded {
                        _ = ImageThumbnailCache.shared.store(data: data, image: decoded, forKey: cacheKey)
                    }
                    return decoded
                }.value
                guard !Task.isCancelled, let self, self.representedItemID == targetID else { return }
                self.imageView.image = image
            } catch {
                // Keep placeholder quietly for scrolled-past cells
            }
        }
    }

    private func thumbnailCacheKey(for item: CameraPhotoItem) -> String {
        "\(item.linkType.shortLabel)-tn-\(item.dedupKey)"
    }
}

import Photos
import UIKit

/// LUMIX Lab-style thumbnail cell for photos already imported to the iPhone.
/// Displays a crisp `RAW` or `RAW+JPG` badge in the **top-right corner** when applicable.
@MainActor
public final class ImportedPhotoCell: UICollectionViewCell {
    public static let reuseIdentifier = "ImportedPhotoCell"

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = .secondarySystemFill
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    /// Top-right corner format badge (`RAW` / `RAW+JPG`).
    private let badgePill: UIView = {
        let v = UIView()
        v.layer.cornerRadius = 6
        v.layer.cornerCurve = .continuous
        v.layer.borderWidth = 0.5
        v.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        v.clipsToBounds = true
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let formatBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 9.5, weight: .bold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let favoriteIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "heart.fill", withConfiguration: cfg))
        iv.tintColor = .white
        iv.layer.shadowColor = UIColor.black.cgColor
        iv.layer.shadowOpacity = 0.55
        iv.layer.shadowRadius = 2.5
        iv.layer.shadowOffset = .zero
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let durationPill: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        l.textColor = .white
        l.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        l.layer.cornerRadius = 5
        l.layer.masksToBounds = true
        l.textAlignment = .center
        l.isHidden = true
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let selectionDimView: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.20)
        v.layer.borderColor = UIColor.systemBlue.cgColor
        v.layer.borderWidth = 2.5
        v.layer.cornerRadius = 9
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let selectionBadgeView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: cfg))
        iv.tintColor = .systemBlue
        iv.backgroundColor = .white
        iv.layer.cornerRadius = 11
        iv.layer.masksToBounds = true
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let unselectedRingView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
        let iv = UIImageView(image: UIImage(systemName: "circle", withConfiguration: cfg))
        iv.tintColor = UIColor.white.withAlphaComponent(0.92)
        iv.layer.shadowColor = UIColor.black.cgColor
        iv.layer.shadowOpacity = 0.45
        iv.layer.shadowRadius = 2
        iv.layer.shadowOffset = .zero
        iv.isHidden = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private var representedAssetID: String?
    private var currentRequestID: PHImageRequestID = PHInvalidImageRequestID
    private weak var imageManager: PHCachingImageManager?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemFill
        contentView.layer.cornerRadius = 9
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        contentView.addSubview(badgePill)
        badgePill.addSubview(formatBadgeLabel)
        contentView.addSubview(favoriteIconView)
        contentView.addSubview(durationPill)
        contentView.addSubview(selectionDimView)
        contentView.addSubview(unselectedRingView)
        contentView.addSubview(selectionBadgeView)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            // Top-right corner RAW / RAW+JPG badge
            badgePill.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            badgePill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            badgePill.heightAnchor.constraint(equalToConstant: 17),

            formatBadgeLabel.topAnchor.constraint(equalTo: badgePill.topAnchor),
            formatBadgeLabel.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor),
            formatBadgeLabel.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 5),
            formatBadgeLabel.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -5),

            favoriteIconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            favoriteIconView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),

            durationPill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            durationPill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            durationPill.heightAnchor.constraint(equalToConstant: 16),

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
        if currentRequestID != PHInvalidImageRequestID {
            imageManager?.cancelImageRequest(currentRequestID)
            currentRequestID = PHInvalidImageRequestID
        }
        representedAssetID = nil
        imageView.image = nil
        badgePill.isHidden = true
        favoriteIconView.isHidden = true
        durationPill.isHidden = true
        selectionDimView.isHidden = true
        selectionBadgeView.isHidden = true
        unselectedRingView.isHidden = true
    }

    public func configure(
        with item: ImportedPhotoItem,
        targetSize: CGSize,
        imageManager: PHCachingImageManager,
        isSelectionMode: Bool,
        isItemSelected: Bool
    ) {
        if currentRequestID != PHInvalidImageRequestID {
            imageManager.cancelImageRequest(currentRequestID)
            currentRequestID = PHInvalidImageRequestID
        }
        self.imageManager = imageManager
        representedAssetID = item.id

        // Top-right RAW / RAW+JPG badge
        if let text = item.format.badgeText {
            formatBadgeLabel.text = text
            badgePill.isHidden = false
            switch item.format {
            case .raw:
                badgePill.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.90)
            case .rawPlusJpg:
                badgePill.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.90)
            case .jpg, .video:
                badgePill.isHidden = true
            }
        } else {
            badgePill.isHidden = true
        }

        favoriteIconView.isHidden = !item.isFavorite

        if item.format == .video && !isSelectionMode {
            let secs = Int(item.duration.rounded())
            durationPill.text = String(format: " %d:%02d ", secs / 60, secs % 60)
            durationPill.isHidden = false
        } else {
            durationPill.isHidden = true
        }

        selectionDimView.isHidden = !isItemSelected
        selectionBadgeView.isHidden = !isItemSelected
        unselectedRingView.isHidden = !(isSelectionMode && !isItemSelected)

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        let expectedID = item.id
        currentRequestID = imageManager.requestImage(
            for: item.asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: options
        ) { [weak self] image, _ in
            Task { @MainActor [weak self] in
                guard let self, self.representedAssetID == expectedID, let image else { return }
                self.imageView.image = image
            }
        }
    }
}

/// Date-group section header modeled after LUMIX Lab's Library timeline (e.g., "今天", "12月20日", "14 张").
@MainActor
public final class ImportedSectionHeaderView: UICollectionReusableView {
    public static let reuseIdentifier = "ImportedSectionHeaderView"

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 15, weight: .semibold)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let countLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        l.textColor = .secondaryLabel
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(titleLabel)
        addSubview(countLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func configure(title: String, count: Int) {
        titleLabel.text = title
        countLabel.text = L10n.tr("albums.section.count", count)
    }
}

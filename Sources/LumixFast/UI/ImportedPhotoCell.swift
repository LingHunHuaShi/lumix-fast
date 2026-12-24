import Photos
import UIKit

/// Crisp edge-to-edge Apple Photos-style cell for the **相册** (Imported Library) tab:
/// - Sharp corners (`cornerRadius = 0`), supports Square (`aspectFill`) and Aspect-Fit (`aspectFit`) grids.
/// - Restrained dark translucent corner badges (`RAW` / `RAW+J` top-right, `▶ 0:15` video badge bottom-right).
/// - Automatically hides text corner badges & heart indicator in 8-column overview mode.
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

    /// Top-right restrained dark format badge (`RAW` / `RAW+J`, or compact video badge in selection mode).
    private let badgePill: UIView = {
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

    private let formatBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let favoriteIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "heart.fill", withConfiguration: cfg))
        iv.tintColor = .white
        iv.layer.shadowColor = UIColor.black.cgColor
        iv.layer.shadowOpacity = 0.55
        iv.layer.shadowRadius = 2.5
        iv.layer.shadowOffset = .zero
        iv.isHidden = true
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let durationPill: UIView = {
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

    private let durationLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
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

    private var representedAssetID: String?
    private var lastRequestedPixelSide: CGFloat = 0
    private var lastRequestWasFastOnly = false
    private var currentRequestID: PHImageRequestID = PHInvalidImageRequestID
    private weak var imageManager: PHCachingImageManager?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemFill
        contentView.clipsToBounds = true

        contentView.addSubview(imageView)
        contentView.addSubview(badgePill)
        badgePill.addSubview(formatBadgeLabel)
        contentView.addSubview(favoriteIconView)
        contentView.addSubview(durationPill)
        durationPill.addSubview(durationLabel)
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

            badgePill.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            badgePill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            badgePill.heightAnchor.constraint(equalToConstant: 16),

            formatBadgeLabel.topAnchor.constraint(equalTo: badgePill.topAnchor),
            formatBadgeLabel.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor),
            formatBadgeLabel.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 4.5),
            formatBadgeLabel.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -4.5),

            favoriteIconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            favoriteIconView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),

            durationPill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            durationPill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            durationPill.heightAnchor.constraint(equalToConstant: 16),

            durationLabel.topAnchor.constraint(equalTo: durationPill.topAnchor),
            durationLabel.bottomAnchor.constraint(equalTo: durationPill.bottomAnchor),
            durationLabel.leadingAnchor.constraint(equalTo: durationPill.leadingAnchor, constant: 4.5),
            durationLabel.trailingAnchor.constraint(equalTo: durationPill.trailingAnchor, constant: -4.5),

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

        applySelectionMetrics(compact: false)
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
        lastRequestedPixelSide = 0
        lastRequestWasFastOnly = false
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
        isItemSelected: Bool,
        aspectMode: GalleryAspectMode = .square,
        showsCornerBadges: Bool = true,
        compactSelection: Bool = false,
        fastDeliveryOnly: Bool = false
    ) {
        let isSameAsset = (representedAssetID == item.id)
        self.imageManager = imageManager
        representedAssetID = item.id

        // Aspect mode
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

        if showsCornerBadges {
            if let text = item.format.badgeText {
                formatBadgeLabel.text = text
                badgePill.isHidden = false
                durationPill.isHidden = true
            } else if item.format == .video {
                let videoText = "▶ \(MediaDurationFormatter.format(seconds: item.duration))"
                if isSelectionMode {
                    formatBadgeLabel.text = videoText
                    badgePill.isHidden = false
                    durationPill.isHidden = true
                } else {
                    badgePill.isHidden = true
                    durationLabel.text = videoText
                    durationPill.isHidden = false
                }
            } else {
                badgePill.isHidden = true
                durationPill.isHidden = true
            }
            favoriteIconView.isHidden = !item.isFavorite
        } else {
            badgePill.isHidden = true
            durationPill.isHidden = true
            favoriteIconView.isHidden = true
        }

        selectionDimView.isHidden = !isItemSelected
        selectionBadgeView.isHidden = !isItemSelected
        unselectedRingView.isHidden = !(isSelectionMode && !isItemSelected)

        // Skip redundant PhotoKit request when reconfiguring selection state on same asset with sufficient resolution
        let requestedSide = max(targetSize.width, targetSize.height)
        let needsQualityUpgrade = (lastRequestWasFastOnly && !fastDeliveryOnly)
        if isSameAsset && imageView.image != nil && !needsQualityUpgrade && requestedSide <= lastRequestedPixelSide * 1.15 {
            return
        }

        if currentRequestID != PHInvalidImageRequestID {
            imageManager.cancelImageRequest(currentRequestID)
            currentRequestID = PHInvalidImageRequestID
        }
        lastRequestedPixelSide = requestedSide
        lastRequestWasFastOnly = fastDeliveryOnly

        let options = PHImageRequestOptions()
        options.deliveryMode = fastDeliveryOnly ? .fastFormat : .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = !fastDeliveryOnly

        let expectedID = item.id
        let contentMode: PHImageContentMode = (aspectMode == .square) ? .aspectFill : .aspectFit
        currentRequestID = imageManager.requestImage(
            for: item.asset,
            targetSize: targetSize,
            contentMode: contentMode,
            options: options
        ) { @Sendable [weak self] image, _ in
            Task { @MainActor [weak self] in
                guard let self, self.representedAssetID == expectedID, let image else { return }
                self.imageView.image = image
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
}

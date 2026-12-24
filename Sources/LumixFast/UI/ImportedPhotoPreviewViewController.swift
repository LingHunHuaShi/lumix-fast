import Photos
import UIKit

/// Single zoomable photo page inside `ImportedPhotoPreviewViewController`.
@MainActor
final class ImportedPhotoPreviewPageViewController: UIViewController, UIScrollViewDelegate {
    let item: ImportedPhotoItem
    let pageIndex: Int
    var onSingleTap: (() -> Void)?

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.minimumZoomScale = 1.0
        sv.maximumZoomScale = 5.0
        sv.showsVerticalScrollIndicator = false
        sv.showsHorizontalScrollIndicator = false
        sv.backgroundColor = .black
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let spinnerGlass = GlassView(style: .regular, shape: .rounded(20), interactive: false)

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.color = .white
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    nonisolated(unsafe) private var requestID: PHImageRequestID = PHInvalidImageRequestID
    nonisolated(unsafe) private var spinnerDelayTask: Task<Void, Never>?

    init(item: ImportedPhotoItem, pageIndex: Int) {
        self.item = item
        self.pageIndex = pageIndex
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        spinnerDelayTask?.cancel()
        if requestID != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        scrollView.delegate = self

        view.addSubview(scrollView)
        scrollView.addSubview(imageView)

        spinnerGlass.isHidden = true
        spinnerGlass.contentView.addSubview(spinner)
        view.addSubview(spinnerGlass)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),

            spinnerGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinnerGlass.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            spinnerGlass.widthAnchor.constraint(equalToConstant: 56),
            spinnerGlass.heightAnchor.constraint(equalToConstant: 56),

            spinner.centerXAnchor.constraint(equalTo: spinnerGlass.contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: spinnerGlass.contentView.centerYAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        loadFullImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let zoomSize = CGSize(
                width: scrollView.bounds.width / 2.6,
                height: scrollView.bounds.height / 2.6
            )
            let rect = CGRect(
                x: point.x - zoomSize.width / 2,
                y: point.y - zoomSize.height / 2,
                width: zoomSize.width,
                height: zoomSize.height
            )
            scrollView.zoom(to: rect, animated: true)
        }
    }

    private func loadFullImage() {
        let scale = max(view.window?.screen.scale ?? 3.0, 2.0)
        let screenSize = view.window?.bounds.size ?? CGSize(width: 430, height: 932)
        let maxSide = max(screenSize.width, screenSize.height) * scale
        let targetSize = CGSize(width: maxSide, height: maxSide)

        spinnerDelayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self, self.imageView.image == nil else { return }
            self.spinnerGlass.isHidden = false
            self.spinner.startAnimating()
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        requestID = PHImageManager.default().requestImage(
            for: item.asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: options
        ) { [weak self] image, info in
            let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let image {
                    self.imageView.image = image
                }
                if !isDegraded {
                    self.spinnerDelayTask?.cancel()
                    self.spinner.stopAnimating()
                    self.spinnerGlass.isHidden = true
                }
            }
        }
    }
}

/// LUMIX Lab-style full-screen Liquid Glass viewer for imported Photos, displaying
/// top-right `RAW` / `RAW+JPG` format badge, parsed EXIF telemetry, favorite, share, and delete actions.
@MainActor
public final class ImportedPhotoPreviewViewController: UIViewController {
    private var items: [ImportedPhotoItem]
    private var currentIndex: Int
    private let onLibraryMutated: (() -> Void)?
    private var isChromeVisible = true
    nonisolated(unsafe) private var exifTask: Task<Void, Never>?

    private let pageVC = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: [.interPageSpacing: 16]
    )

    private let topDimmingView = DimmingGradientView(edge: .top, color: .black, maxAlpha: 0.56)
    private let bottomDimmingView = DimmingGradientView(edge: .bottom, color: .black, maxAlpha: 0.68)

    /// Top-right corner format badge on the preview (`RAW` / `RAW+JPG`).
    private let topRightBadgePill: UIView = {
        let v = UIView()
        v.layer.cornerRadius = 8
        v.layer.cornerCurve = .continuous
        v.layer.borderWidth = 0.75
        v.layer.borderColor = UIColor.white.withAlphaComponent(0.32).cgColor
        v.clipsToBounds = true
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let topRightBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 11.5, weight: .bold)
        l.textColor = .white
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let bottomGlass = GlassView(style: .regular, shape: .rounded(26), interactive: false)

    private let filenameLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        l.textColor = .white
        l.numberOfLines = 1
        l.lineBreakMode = .byTruncatingMiddle
        return l
    }()

    private let exifLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        l.textColor = UIColor.white.withAlphaComponent(0.86)
        l.numberOfLines = 2
        return l
    }()

    private let dateLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        l.textColor = UIColor.white.withAlphaComponent(0.66)
        return l
    }()

    private let favoriteButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.favorite"), systemImage: "heart", role: .standard, tint: .white, compact: true)
    }()

    private let shareButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.share"), systemImage: "square.and.arrow.up", role: .prominent, tint: .systemBlue, compact: true)
    }()

    private let deleteButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.delete"), systemImage: "trash", role: .standard, tint: .systemRed, compact: true)
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    public init(
        items: [ImportedPhotoItem],
        initialIndex: Int,
        onLibraryMutated: (() -> Void)? = nil
    ) {
        self.items = items
        self.currentIndex = max(0, min(initialIndex, items.count - 1))
        self.onLibraryMutated = onLibraryMutated
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        exifTask?.cancel()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        navigationController?.overrideUserInterfaceStyle = .dark
        LiquidGlass.configureNavigationBar(navigationController?.navigationBar)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(didTapClose)
        )

        addChild(pageVC)
        view.addSubview(pageVC.view)
        pageVC.view.translatesAutoresizingMaskIntoConstraints = false
        pageVC.didMove(toParent: self)
        pageVC.dataSource = self
        pageVC.delegate = self

        let initialPage = makePage(at: currentIndex)
        pageVC.setViewControllers([initialPage], direction: .forward, animated: false)

        view.addSubview(topDimmingView)
        view.addSubview(bottomDimmingView)
        view.addSubview(topRightBadgePill)
        topRightBadgePill.addSubview(topRightBadgeLabel)
        view.addSubview(bottomGlass)

        let actionRow = UIStackView(arrangedSubviews: [favoriteButton, shareButton, deleteButton])
        actionRow.axis = .horizontal
        actionRow.spacing = 10
        actionRow.distribution = .fillEqually

        let infoStack = UIStackView(arrangedSubviews: [filenameLabel, exifLabel, dateLabel, actionRow])
        infoStack.axis = .vertical
        infoStack.spacing = 6
        infoStack.setCustomSpacing(12, after: dateLabel)
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        bottomGlass.contentView.addSubview(infoStack)

        NSLayoutConstraint.activate([
            pageVC.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageVC.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageVC.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageVC.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topDimmingView.topAnchor.constraint(equalTo: view.topAnchor),
            topDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topDimmingView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 48),

            bottomDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomDimmingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomDimmingView.heightAnchor.constraint(equalToConstant: 210),

            topRightBadgePill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            topRightBadgePill.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            topRightBadgePill.heightAnchor.constraint(equalToConstant: 24),

            topRightBadgeLabel.topAnchor.constraint(equalTo: topRightBadgePill.topAnchor),
            topRightBadgeLabel.bottomAnchor.constraint(equalTo: topRightBadgePill.bottomAnchor),
            topRightBadgeLabel.leadingAnchor.constraint(equalTo: topRightBadgePill.leadingAnchor, constant: 9),
            topRightBadgeLabel.trailingAnchor.constraint(equalTo: topRightBadgePill.trailingAnchor, constant: -9),

            bottomGlass.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            bottomGlass.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            bottomGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),

            infoStack.topAnchor.constraint(equalTo: bottomGlass.contentView.topAnchor, constant: 14),
            infoStack.leadingAnchor.constraint(equalTo: bottomGlass.contentView.leadingAnchor, constant: 16),
            infoStack.trailingAnchor.constraint(equalTo: bottomGlass.contentView.trailingAnchor, constant: -16),
            infoStack.bottomAnchor.constraint(equalTo: bottomGlass.contentView.bottomAnchor, constant: -14),
            actionRow.heightAnchor.constraint(equalToConstant: 38)
        ])

        favoriteButton.addTarget(self, action: #selector(didTapFavorite), for: .touchUpInside)
        shareButton.addTarget(self, action: #selector(didTapShare), for: .touchUpInside)
        deleteButton.addTarget(self, action: #selector(didTapDelete), for: .touchUpInside)

        refreshChrome()
    }

    private func makePage(at index: Int) -> ImportedPhotoPreviewPageViewController {
        let page = ImportedPhotoPreviewPageViewController(item: items[index], pageIndex: index)
        page.onSingleTap = { [weak self] in
            self?.toggleChrome()
        }
        return page
    }

    private func toggleChrome() {
        isChromeVisible.toggle()
        let show = isChromeVisible
        navigationController?.setNavigationBarHidden(!show, animated: true)
        UIView.animate(withDuration: 0.24, delay: 0, options: [.allowUserInteraction]) {
            self.topDimmingView.alpha = show ? 1 : 0
            self.bottomDimmingView.alpha = show ? 1 : 0
            self.topRightBadgePill.alpha = show ? 1 : 0
            self.bottomGlass.alpha = show ? 1 : 0
            self.bottomGlass.transform = show ? .identity : CGAffineTransform(translationX: 0, y: 18)
        }
    }

    private func refreshChrome() {
        guard currentIndex >= 0, currentIndex < items.count else { return }
        let item = items[currentIndex]
        title = "\(currentIndex + 1) / \(items.count)"

        // Top-right RAW / RAW+JPG badge
        if let badgeText = item.format.badgeText {
            topRightBadgeLabel.text = badgeText
            topRightBadgePill.isHidden = false
            switch item.format {
            case .raw:
                topRightBadgePill.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.92)
            case .rawPlusJpg:
                topRightBadgePill.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.92)
            case .jpg, .video:
                topRightBadgePill.isHidden = true
            }
        } else {
            topRightBadgePill.isHidden = true
        }

        let sizeStr = item.totalBytes > 0
            ? ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
            : ""
        let dims = (item.pixelWidth > 0 && item.pixelHeight > 0)
            ? "\(item.pixelWidth)×\(item.pixelHeight)"
            : ""
        let summaryParts = [item.primaryFilename, dims, sizeStr].filter { !$0.isEmpty }
        filenameLabel.text = summaryParts.joined(separator: "  ·  ")

        if item.creationDate != .distantPast {
            dateLabel.text = Self.dateFormatter.string(from: item.creationDate)
        } else {
            dateLabel.text = item.format.displayLabel
        }

        LiquidGlass.configure(
            favoriteButton,
            title: item.isFavorite ? L10n.tr("common.favorited") : L10n.tr("common.favorite"),
            systemImage: item.isFavorite ? "heart.fill" : "heart",
            role: item.isFavorite ? .prominent : .standard,
            tint: item.isFavorite ? .systemPink : .white,
            compact: true
        )

        // Load EXIF asynchronously
        exifLabel.text = item.format == .rawPlusJpg ? L10n.tr("preview.raw_jpg_pair") : item.format.displayLabel
        exifTask?.cancel()
        let assetBox = SendablePHAsset(item.asset)
        let expectedID = item.id
        exifTask = Task { [weak self] in
            let exif = await ImportedPhotosRepository.loadEXIF(for: assetBox)
            guard !Task.isCancelled, let self,
                  self.currentIndex < self.items.count,
                  self.items[self.currentIndex].id == expectedID else { return }
            if let line = exif?.compactLine {
                if let lens = exif?.lensModel, !lens.isEmpty {
                    self.exifLabel.text = "\(line)\n\(lens)"
                } else {
                    self.exifLabel.text = line
                }
            }
        }
    }

    @objc private func didTapClose() {
        dismiss(animated: true)
    }

    @objc private func didTapFavorite() {
        guard currentIndex < items.count else { return }
        let item = items[currentIndex]
        let nextFavorite = !item.isFavorite
        let assetBox = SendablePHAsset(item.asset)

        Task { [weak self] in
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetChangeRequest(for: assetBox.asset)
                    req.isFavorite = nextFavorite
                }
                guard let self else { return }
                if let refreshed = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject {
                    self.items[self.currentIndex] = ImportedPhotosRepository.classify(asset: refreshed)
                }
                self.refreshChrome()
                self.onLibraryMutated?()
            } catch {
                DebugLogger.shared.warn("Library", "切换收藏状态失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func didTapShare() {
        guard currentIndex < items.count else { return }
        let item = items[currentIndex]
        shareButton.isEnabled = false

        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat

        PHImageManager.default().requestImageDataAndOrientation(for: item.asset, options: options) { [weak self] data, _, _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.shareButton.isEnabled = true
                guard let data, let image = UIImage(data: data) else { return }
                let sheet = UIActivityViewController(activityItems: [image], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = self.shareButton
                self.present(sheet, animated: true)
            }
        }
    }

    @objc private func didTapDelete() {
        guard currentIndex < items.count else { return }
        let item = items[currentIndex]
        let assetBox = SendablePHAsset(item.asset)

        Task { [weak self] in
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.deleteAssets([assetBox.asset] as NSFastEnumeration)
                }
                await ImportHistoryStore.shared.removeAssetIdentifiers([item.id])
                guard let self else { return }
                self.items.remove(at: self.currentIndex)
                self.onLibraryMutated?()
                if self.items.isEmpty {
                    self.dismiss(animated: true)
                    return
                }
                self.currentIndex = min(self.currentIndex, self.items.count - 1)
                let nextPage = self.makePage(at: self.currentIndex)
                self.pageVC.setViewControllers([nextPage], direction: .forward, animated: true)
                self.refreshChrome()
            } catch {
                // User cancelled Photos delete prompt or deletion failed
            }
        }
    }
}

extension ImportedPhotoPreviewViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? ImportedPhotoPreviewPageViewController,
              page.pageIndex > 0 else { return nil }
        return makePage(at: page.pageIndex - 1)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? ImportedPhotoPreviewPageViewController,
              page.pageIndex + 1 < items.count else { return nil }
        return makePage(at: page.pageIndex + 1)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        if completed, let page = pageViewController.viewControllers?.first as? ImportedPhotoPreviewPageViewController {
            currentIndex = page.pageIndex
            refreshChrome()
        }
    }
}

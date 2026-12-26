@preconcurrency import AVFoundation
@preconcurrency import AVKit
import Photos
import UIKit

/// Single zoomable photo/video page inside `ImportedPhotoPreviewViewController`.
@MainActor
final class ImportedPhotoPreviewPageViewController: UIViewController, UIScrollViewDelegate {
    let item: ImportedPhotoItem
    let pageIndex: Int
    var onSingleTap: (() -> Void)?
    var onSwipeUpInfo: (() -> Void)?
    var onPlayVideoTapped: ((ImportedPhotoItem) -> Void)?
    var isZoomedIn: Bool { scrollView.zoomScale > 1.05 }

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

    private let playGlass = GlassView(style: .regular, shape: .capsule, interactive: true)

    private let playButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(
            systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
        )
        cfg.baseForegroundColor = .white
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let spinnerGlass = GlassView(style: .regular, shape: .rounded(20), interactive: false)

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.color = .white
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let imageManager: PHImageManager
    nonisolated(unsafe) private var requestID: PHImageRequestID = PHInvalidImageRequestID
    nonisolated(unsafe) private var spinnerDelayTask: Task<Void, Never>?

    init(item: ImportedPhotoItem, pageIndex: Int, imageManager: PHImageManager) {
        self.item = item
        self.pageIndex = pageIndex
        self.imageManager = imageManager
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        spinnerDelayTask?.cancel()
        if requestID != PHInvalidImageRequestID {
            imageManager.cancelImageRequest(requestID)
        }
    }

    func deactivatePage() {
        if isViewLoaded, scrollView.zoomScale != 1.0 {
            scrollView.setZoomScale(1.0, animated: false)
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

        playGlass.isHidden = (item.format != .video)
        playGlass.contentView.addSubview(playButton)
        view.addSubview(playGlass)
        playButton.addTarget(self, action: #selector(didTapPlayVideo), for: .touchUpInside)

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
            spinner.centerYAnchor.constraint(equalTo: spinnerGlass.contentView.centerYAnchor),

            playGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            playGlass.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            playGlass.widthAnchor.constraint(equalToConstant: 68),
            playGlass.heightAnchor.constraint(equalToConstant: 68),

            playButton.topAnchor.constraint(equalTo: playGlass.contentView.topAnchor),
            playButton.bottomAnchor.constraint(equalTo: playGlass.contentView.bottomAnchor),
            playButton.leadingAnchor.constraint(equalTo: playGlass.contentView.leadingAnchor),
            playButton.trailingAnchor.constraint(equalTo: playGlass.contentView.trailingAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp))
        swipeUp.direction = .up
        scrollView.addGestureRecognizer(swipeUp)

        loadFullImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        item.format == .video ? nil : imageView
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleSwipeUp() {
        guard scrollView.zoomScale <= 1.05 else { return }
        onSwipeUpInfo?()
    }

    @objc private func didTapPlayVideo() {
        onPlayVideoTapped?(item)
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard item.format != .video else {
            onPlayVideoTapped?(item)
            return
        }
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
        let scale = max(traitCollection.displayScale, 2.0)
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

        requestID = imageManager.requestImage(
            for: item.asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: options
        ) { @Sendable [weak self] image, info in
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

/// Minimal Apple Photos-style full-screen viewer for imported photos & videos:
/// - Clean single-row 54pt bottom Liquid Glass capsule (`分享` · `收藏` · `ⓘ` · `删除`).
/// - Native `.medium()` EXIF & file inspector sheet triggered by `ⓘ` or swipe up.
/// - Centered glass Play button + native `AVPlayerViewController` playback and video-aware sharing.
@MainActor
public final class ImportedPhotoPreviewViewController: UIViewController {
    private var items: [ImportedPhotoItem]
    private var currentIndex: Int
    private let onLibraryMutated: (() -> Void)?
    private var isChromeVisible = true
    private var cachedEXIFByID: [String: ImportedPhotoEXIF] = [:]
    nonisolated(unsafe) private var exifTask: Task<Void, Never>?
    private let imageManager = PHCachingImageManager()
    private lazy var dismissPanGesture: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        g.delegate = self
        return g
    }()

    private let navSubtitleFallback = NavigationSubtitleFallbackView()

    private let pageVC = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: [.interPageSpacing: 16]
    )

    private let topDimmingView = DimmingGradientView(edge: .top, color: .black, maxAlpha: 0.48)
    private let bottomDimmingView = DimmingGradientView(edge: .bottom, color: .black, maxAlpha: 0.56)

    private let bottomCapsule = GlassView(style: .regular, shape: .capsule, interactive: false)

    private let shareButton = ImportedPhotoPreviewViewController.makeToolbarIconButton(systemName: "square.and.arrow.up", tint: .white)
    private let favoriteButton = ImportedPhotoPreviewViewController.makeToolbarIconButton(systemName: "heart", tint: .white)
    private let infoButton = ImportedPhotoPreviewViewController.makeToolbarIconButton(systemName: "info.circle", tint: .white)
    private let deleteButton = ImportedPhotoPreviewViewController.makeToolbarIconButton(systemName: "trash", tint: .systemRed)

    private static var cachedSubtitleLocaleId: String = ""
    private static let subtitleDateFormatter = DateFormatter()

    private static func formatSubtitleDate(_ date: Date) -> String {
        let locale = L10n.locale
        if cachedSubtitleLocaleId != locale.identifier {
            cachedSubtitleLocaleId = locale.identifier
            subtitleDateFormatter.locale = locale
            subtitleDateFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMdHm", options: 0, locale: locale) ?? "MMM d HH:mm"
        }
        return subtitleDateFormatter.string(from: date)
    }

    private static let fullDateFormatter: DateFormatter = {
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

    public override var prefersStatusBarHidden: Bool {
        !isChromeVisible
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        .lightContent
    }

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        imageManager.stopCachingImagesForAllAssets()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        navigationController?.overrideUserInterfaceStyle = .dark
        navigationController?.view.backgroundColor = .clear
        LiquidGlass.configureNavigationBar(navigationController?.navigationBar)
        view.addGestureRecognizer(dismissPanGesture)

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
        view.addSubview(bottomCapsule)

        let actionRow = UIStackView(arrangedSubviews: [shareButton, favoriteButton, infoButton, deleteButton])
        actionRow.axis = .horizontal
        actionRow.distribution = .fillEqually
        actionRow.alignment = .center
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        bottomCapsule.contentView.addSubview(actionRow)

        NSLayoutConstraint.activate([
            pageVC.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageVC.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageVC.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageVC.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topDimmingView.topAnchor.constraint(equalTo: view.topAnchor),
            topDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topDimmingView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 44),

            bottomDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomDimmingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomDimmingView.heightAnchor.constraint(equalToConstant: 120),

            bottomCapsule.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bottomCapsule.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            bottomCapsule.widthAnchor.constraint(equalToConstant: 264),
            bottomCapsule.heightAnchor.constraint(equalToConstant: 54),

            actionRow.topAnchor.constraint(equalTo: bottomCapsule.contentView.topAnchor),
            actionRow.bottomAnchor.constraint(equalTo: bottomCapsule.contentView.bottomAnchor),
            actionRow.leadingAnchor.constraint(equalTo: bottomCapsule.contentView.leadingAnchor, constant: 8),
            actionRow.trailingAnchor.constraint(equalTo: bottomCapsule.contentView.trailingAnchor, constant: -8)
        ])

        shareButton.addTarget(self, action: #selector(didTapShare), for: .touchUpInside)
        favoriteButton.addTarget(self, action: #selector(didTapFavorite), for: .touchUpInside)
        infoButton.addTarget(self, action: #selector(didTapInfo), for: .touchUpInside)
        deleteButton.addTarget(self, action: #selector(didTapDelete), for: .touchUpInside)

        refreshChrome()
        prewarmAdjacentPages()
    }

    private static func makeToolbarIconButton(systemName: String, tint: UIColor) -> UIButton {
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(
            systemName: systemName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        )
        cfg.baseForegroundColor = tint
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    private func makePage(at index: Int) -> ImportedPhotoPreviewPageViewController {
        let page = ImportedPhotoPreviewPageViewController(item: items[index], pageIndex: index, imageManager: imageManager)
        page.onSingleTap = { [weak self] in
            self?.toggleChrome()
        }
        page.onSwipeUpInfo = { [weak self] in
            self?.didTapInfo()
        }
        page.onPlayVideoTapped = { [weak self] videoItem in
            self?.playVideo(videoItem)
        }
        return page
    }

    private func prewarmAdjacentPages() {
        let candidateIndices = [currentIndex - 1, currentIndex + 1]
        let assets: [PHAsset] = candidateIndices.compactMap { idx in
            guard idx >= 0 && idx < items.count else { return nil }
            let candidate = items[idx]
            guard candidate.format != .video else { return nil }
            return candidate.asset
        }
        guard !assets.isEmpty else { return }

        let scale = max(traitCollection.displayScale, 2.0)
        let screenSize = view.window?.bounds.size ?? CGSize(width: 430, height: 932)
        let maxSide = max(screenSize.width, screenSize.height) * scale
        let targetSize = CGSize(width: maxSide, height: maxSide)

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false

        imageManager.startCachingImages(for: assets, targetSize: targetSize, contentMode: .aspectFit, options: options)
    }

    private func toggleChrome() {
        isChromeVisible.toggle()
        let show = isChromeVisible
        navigationController?.setNavigationBarHidden(!show, animated: true)
        UIView.animate(withDuration: 0.24, delay: 0, options: [.allowUserInteraction]) {
            self.setNeedsStatusBarAppearanceUpdate()
            self.topDimmingView.alpha = show ? 1 : 0
            self.bottomDimmingView.alpha = show ? 1 : 0
            self.bottomCapsule.alpha = show ? 1 : 0
            self.bottomCapsule.transform = show ? .identity : CGAffineTransform(translationX: 0, y: 16)
        }
    }

    private func refreshChrome() {
        guard currentIndex >= 0, currentIndex < items.count else { return }
        let item = items[currentIndex]

        var subParts: [String] = []
        if let badge = item.format.badgeText {
            subParts.append(badge)
        } else if item.format == .video {
            subParts.append(L10n.tr("preview.video_subtitle", MediaDurationFormatter.format(seconds: item.duration)))
        }
        if item.creationDate != .distantPast {
            subParts.append(Self.formatSubtitleDate(item.creationDate))
        }
        navigationItem.setAdaptiveTitle(
            "\(currentIndex + 1) / \(items.count)",
            subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · "),
            fallbackView: navSubtitleFallback,
            lightOnDark: true
        )

        var favCfg = favoriteButton.configuration ?? .plain()
        favCfg.image = UIImage(
            systemName: item.isFavorite ? "heart.fill" : "heart",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        )
        favCfg.baseForegroundColor = item.isFavorite ? .systemPink : .white
        favoriteButton.configuration = favCfg

        // Pre-warm EXIF silently in background so tapping ⓘ opens instantaneously
        if item.format != .video, cachedEXIFByID[item.id] == nil {
            exifTask?.cancel()
            let assetBox = SendablePHAsset(item.asset)
            let expectedID = item.id
            exifTask = Task { [weak self] in
                if let exif = await ImportedPhotosRepository.loadEXIF(for: assetBox), !Task.isCancelled {
                    self?.cachedEXIFByID[expectedID] = exif
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func didTapClose() {
        dismiss(animated: true)
    }

    @objc private func didTapInfo() {
        guard currentIndex >= 0, currentIndex < items.count else { return }
        let item = items[currentIndex]

        if item.format != .video, cachedEXIFByID[item.id] == nil {
            let assetBox = SendablePHAsset(item.asset)
            Task { [weak self] in
                let exif = await ImportedPhotosRepository.loadEXIF(for: assetBox)
                guard let self else { return }
                if let exif {
                    self.cachedEXIFByID[item.id] = exif
                }
                self.presentInspectorSheet(for: item, exif: exif)
            }
        } else {
            presentInspectorSheet(for: item, exif: cachedEXIFByID[item.id])
        }
    }

    private func presentInspectorSheet(for item: ImportedPhotoItem, exif: ImportedPhotoEXIF?) {
        var sections: [InfoSheetSection] = []

        // 1. Camera & Exposure section (if EXIF available)
        if let exif {
            var exifRows: [InfoSheetSection.Row] = []
            let chips = [exif.focalLengthText, exif.apertureText, exif.shutterText, exif.isoText].compactMap { $0 }
            if !chips.isEmpty {
                exifRows.append(.chips(chips))
            }
            if let camera = exif.cameraModel {
                exifRows.append(.keyValue(label: L10n.tr("preview.info.camera"), value: camera))
            }
            if let lens = exif.lensModel {
                exifRows.append(.keyValue(label: L10n.tr("preview.info.lens"), value: lens))
            }
            if !exifRows.isEmpty {
                sections.append(InfoSheetSection(title: L10n.tr("preview.info.exif_section"), rows: exifRows))
            }
        }

        // 2. File & Media details section
        var fileRows: [InfoSheetSection.Row] = [
            .keyValue(label: L10n.tr("preview.info.filename"), value: item.primaryFilename, monospaced: true),
            .keyValue(label: L10n.tr("preview.info.format"), value: item.format.displayLabel)
        ]
        if let rawName = item.rawFilename, let jpgName = item.jpgFilename {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.raw_file"), value: rawName, monospaced: true))
            fileRows.append(.keyValue(label: L10n.tr("preview.info.jpg_file"), value: jpgName, monospaced: true))
        }
        if item.pixelWidth > 0 && item.pixelHeight > 0 {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.resolution"), value: "\(item.pixelWidth) × \(item.pixelHeight)", monospaced: true))
        }
        if item.format == .video {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.duration"), value: MediaDurationFormatter.format(seconds: item.duration), monospaced: true))
        }
        if item.totalBytes > 0 {
            fileRows.append(.keyValue(
                label: L10n.tr("preview.info.file_size"),
                value: ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file),
                monospaced: true
            ))
        }
        if item.creationDate != .distantPast {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.capture_time"), value: Self.fullDateFormatter.string(from: item.creationDate), monospaced: true))
        }
        sections.append(InfoSheetSection(title: L10n.tr("preview.info.media_title"), rows: fileRows))

        InfoSheetViewController.present(
            from: self,
            title: L10n.tr("preview.info.title"),
            sections: sections
        )
    }

    private func playVideo(_ item: ImportedPhotoItem) {
        let assetBox = SendablePHAsset(item.asset)
        Task { [weak self] in
            let boxed = await ImportedPhotosRepository.loadPlayerItem(for: assetBox)
            guard let self else { return }
            guard let boxed else {
                self.showGlassToast(L10n.tr("preview.toast.video_player_failed"))
                return
            }
            let player = AVPlayer(playerItem: boxed.item)
            let playerVC = AVPlayerViewController()
            playerVC.player = player
            self.present(playerVC, animated: true) {
                player.play()
            }
        }
    }

    @objc private func didTapFavorite() {
        guard currentIndex < items.count else { return }
        let item = items[currentIndex]
        let nextFavorite = !item.isFavorite
        let assetBox = SendablePHAsset(item.asset)
        favoriteButton.isEnabled = false

        Task { [weak self] in
            defer { self?.favoriteButton.isEnabled = true }
            do {
                try await ImportedPhotosRepository.setFavorite(nextFavorite, for: assetBox)
                guard let self else { return }
                if let idx = self.items.firstIndex(where: { $0.id == item.id }),
                   let refreshed = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject {
                    self.items[idx] = ImportedPhotosRepository.classify(asset: refreshed)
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
        let assetBox = SendablePHAsset(item.asset)
        let stageDir = (item.format == .video) ? nil : ImportedPhotosRepository.makeShareStagingDirectory()
        shareButton.isEnabled = false

        Task { [weak self] in
            defer { self?.shareButton.isEnabled = true }
            let activityItem: Any?
            if item.format == .video {
                activityItem = await ImportedPhotosRepository.loadShareVideoURL(for: assetBox)
            } else if let fileURL = await ImportedPhotosRepository.loadSharePhotoFileURL(for: assetBox, inDirectory: stageDir) {
                activityItem = fileURL
            } else {
                activityItem = await ImportedPhotosRepository.loadShareImage(for: assetBox)
            }
            guard let self else {
                if let stageDir {
                    try? FileManager.default.removeItem(at: stageDir)
                }
                return
            }
            guard let activityItem else {
                if let stageDir {
                    try? FileManager.default.removeItem(at: stageDir)
                }
                if item.format == .video {
                    self.showGlassToast(L10n.tr("preview.toast.video_read_failed"))
                }
                return
            }
            let sheet = UIActivityViewController(activityItems: [activityItem], applicationActivities: nil)
            if let winStyle = self.view.window?.traitCollection.userInterfaceStyle, winStyle != .unspecified {
                sheet.overrideUserInterfaceStyle = winStyle
            }
            sheet.popoverPresentationController?.sourceView = self.shareButton
            sheet.completionWithItemsHandler = { _, _, _, _ in
                if let stageDir {
                    Task.detached(priority: .background) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        try? FileManager.default.removeItem(at: stageDir)
                    }
                }
            }
            self.present(sheet, animated: true)
        }
    }

    @objc private func didTapDelete() {
        guard currentIndex < items.count else { return }
        let item = items[currentIndex]
        let assetBox = SendablePHAsset(item.asset)
        deleteButton.isEnabled = false

        Task { [weak self] in
            defer { self?.deleteButton.isEnabled = true }
            do {
                try await ImportedPhotosRepository.deleteAssets([assetBox])
                await ImportHistoryStore.shared.removeAssetIdentifiers([item.id])
                guard let self else { return }
                if let removedIdx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items.remove(at: removedIdx)
                    if removedIdx < self.currentIndex {
                        self.currentIndex -= 1
                    }
                }
                self.onLibraryMutated?()
                if self.items.isEmpty {
                    self.dismiss(animated: true)
                    return
                }
                self.currentIndex = max(0, min(self.currentIndex, self.items.count - 1))
                let nextPage = self.makePage(at: self.currentIndex)
                self.pageVC.setViewControllers([nextPage], direction: .forward, animated: true)
                self.refreshChrome()
                self.prewarmAdjacentPages()
            } catch {
                if (error as? PHPhotosError)?.code != .userCancelled {
                    DebugLogger.shared.warn("Library", "删除照片失败: \(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
        let t = gesture.translation(in: view)
        let dy = max(0, t.y)
        let dx = t.x * 0.35
        let progress = min(1.0, dy / 240.0)

        switch gesture.state {
        case .changed:
            let scale = 1.0 - progress * 0.14
            pageVC.view.transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
            view.backgroundColor = UIColor.black.withAlphaComponent(1.0 - progress * 0.55)
            if isChromeVisible {
                let chromeAlpha = 1.0 - progress
                topDimmingView.alpha = chromeAlpha
                bottomDimmingView.alpha = chromeAlpha
                bottomCapsule.alpha = chromeAlpha
                navigationController?.navigationBar.alpha = chromeAlpha
            }
        case .ended, .cancelled, .failed:
            let vy = gesture.velocity(in: view).y
            if gesture.state == .ended && (dy > 88 || vy > 750) {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
                    self.pageVC.view.transform = CGAffineTransform(translationX: dx, y: self.view.bounds.height * 0.45).scaledBy(x: 0.82, y: 0.82)
                    self.pageVC.view.alpha = 0
                    self.view.backgroundColor = .clear
                    self.topDimmingView.alpha = 0
                    self.bottomDimmingView.alpha = 0
                    self.bottomCapsule.alpha = 0
                    self.navigationController?.navigationBar.alpha = 0
                } completion: { _ in
                    self.dismiss(animated: false)
                }
            } else {
                UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                    self.pageVC.view.transform = .identity
                    self.pageVC.view.alpha = 1
                    self.view.backgroundColor = .black
                    if self.isChromeVisible {
                        self.topDimmingView.alpha = 1
                        self.bottomDimmingView.alpha = 1
                        self.bottomCapsule.alpha = 1
                        self.navigationController?.navigationBar.alpha = 1
                    }
                }
            }
        default:
            break
        }
    }
}

extension ImportedPhotoPreviewViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture,
              (pageVC.viewControllers?.first as? ImportedPhotoPreviewPageViewController)?.isZoomedIn != true else {
            return false
        }
        let v = dismissPanGesture.velocity(in: view)
        return v.y > 0 && abs(v.y) > abs(v.x) * 1.35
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
            for prev in previousViewControllers {
                if let prevPage = prev as? ImportedPhotoPreviewPageViewController, prevPage !== page {
                    prevPage.deactivatePage()
                }
            }
            refreshChrome()
            prewarmAdjacentPages()
        }
    }
}

import UIKit

/// Single-photo zoomable page inside `PhotoPreviewPagerViewController`.
@MainActor
final class PhotoPreviewPageViewController: UIViewController, UIScrollViewDelegate {
    let item: CameraPhotoItem
    let pageIndex: Int
    private let source: any CameraPhotoSource
    var isActivePage: Bool
    var onSingleTap: (() -> Void)?
    var onSwipeUpInfo: (() -> Void)?
    var onPrimaryImageLoaded: (() -> Void)?
    var onThumbnailHealed: ((String) -> Void)?
    private(set) var isPrimaryImageLoaded = false
    var isZoomedIn: Bool { scrollView.zoomScale > 1.05 }

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.minimumZoomScale = 1.0
        sv.maximumZoomScale = 4.5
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

    private let videoHintPill: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.black.withAlphaComponent(0.60)
        v.layer.cornerRadius = 14
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let videoHintLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        l.textColor = .white
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let spinnerGlass = GlassView(style: .regular, shape: .rounded(20), interactive: false)

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.color = .white
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let retryButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("common.retry"),
            systemImage: "arrow.clockwise",
            role: .standard,
            tint: .white,
            compact: true
        )
        b.isHidden = true
        return b
    }()

    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    nonisolated(unsafe) private var placeholderTask: Task<Void, Never>?
    nonisolated(unsafe) private var spinnerDelayTask: Task<Void, Never>?
    private var currentLoadPriority: CameraWorkPriority = .previewPrewarm

    init(item: CameraPhotoItem, pageIndex: Int, source: any CameraPhotoSource, isActivePage: Bool) {
        self.item = item
        self.pageIndex = pageIndex
        self.source = source
        self.isActivePage = isActivePage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
        placeholderTask?.cancel()
        spinnerDelayTask?.cancel()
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

        retryButton.addTarget(self, action: #selector(didTapRetry), for: .touchUpInside)
        view.addSubview(retryButton)

        videoHintPill.addSubview(videoHintLabel)
        view.addSubview(videoHintPill)
        if item.format == .video {
            let dur = item.durationText.map { " · \($0)" } ?? ""
            videoHintLabel.text = L10n.tr("preview.camera_video_hint", dur)
            videoHintPill.isHidden = false
        }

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

            retryButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            retryButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            videoHintPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            videoHintPill.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            videoHintLabel.topAnchor.constraint(equalTo: videoHintPill.topAnchor, constant: 8),
            videoHintLabel.bottomAnchor.constraint(equalTo: videoHintPill.bottomAnchor, constant: -8),
            videoHintLabel.leadingAnchor.constraint(equalTo: videoHintPill.leadingAnchor, constant: 14),
            videoHintLabel.trailingAnchor.constraint(equalTo: videoHintPill.trailingAnchor, constant: -14)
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

        loadPreviewImage(priority: isActivePage ? .activePreview : .previewPrewarm)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !isPrimaryImageLoaded && loadTask == nil {
            loadPreviewImage(priority: isActivePage ? .activePreview : .previewPrewarm)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !isActivePage || isBeingDismissed {
            cancelPendingLoad()
        }
    }

    func activateAsCurrentPage() {
        isActivePage = true
        guard isViewLoaded else { return }
        if isPrimaryImageLoaded {
            onPrimaryImageLoaded?()
            return
        }
        if loadTask == nil || currentLoadPriority < .activePreview {
            loadPreviewImage(priority: .activePreview)
        }
    }

    func deactivatePage() {
        isActivePage = false
        cancelPendingLoad()
        if isViewLoaded, scrollView.zoomScale != 1.0 {
            scrollView.setZoomScale(1.0, animated: false)
        }
        retryButton.isHidden = true
    }

    func cancelPendingLoad() {
        loadTask?.cancel()
        loadTask = nil
        placeholderTask?.cancel()
        placeholderTask = nil
        spinnerDelayTask?.cancel()
        spinnerDelayTask = nil
        spinner.stopAnimating()
        spinnerGlass.isHidden = true
    }

    @objc private func didTapRetry() {
        retryButton.isHidden = true
        loadPreviewImage(priority: .activePreview)
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleSwipeUp() {
        guard scrollView.zoomScale <= 1.05 else { return }
        onSwipeUpInfo?()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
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

    private func loadPreviewImage(priority: CameraWorkPriority) {
        let thumbKey = "tn-\(item.dedupKey)"
        let previewKey = "lrg-\(item.dedupKey)"
        retryButton.isHidden = true

        if let cachedLarge = ImageThumbnailCache.shared.memoryImage(forKey: previewKey) {
            cancelPendingLoad()
            retryButton.isHidden = true
            imageView.image = cachedLarge
            isPrimaryImageLoaded = true
            onPrimaryImageLoaded?()
            return
        }
        if imageView.image == nil {
            if let cachedThumb = ImageThumbnailCache.shared.memoryImage(forKey: thumbKey) {
                imageView.image = cachedThumb
            } else {
                let dedupKey = item.dedupKey
                placeholderTask?.cancel()
                placeholderTask = Task(priority: .userInitiated) { [weak self] in
                    if let diskThumb = await ImageThumbnailCache.shared.loadDiskListThumbnail(
                        forDedupKey: dedupKey,
                        memoryKey: thumbKey
                    ), !Task.isCancelled, let self, !self.isPrimaryImageLoaded, self.imageView.image == nil {
                        self.imageView.image = diskThumb
                    }
                }
            }
        }

        spinnerDelayTask?.cancel()
        if priority >= .activePreview {
            spinnerDelayTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !Task.isCancelled, let self, self.isActivePage, !self.isPrimaryImageLoaded else { return }
                self.spinnerGlass.isHidden = false
                self.spinner.startAnimating()
            }
        } else {
            spinner.stopAnimating()
            spinnerGlass.isHidden = true
        }

        let previousTask = loadTask
        currentLoadPriority = priority

        let newTask = Task(priority: priority >= .activePreview ? .userInitiated : .utility) { [weak self] in
            guard let self else { return }
            do {
                let img = try await self.source.loadPreviewImage(for: self.item, priority: priority)
                guard !Task.isCancelled else { return }
                ImageThumbnailCache.shared.store(image: img, forKey: previewKey)
                self.retryButton.isHidden = true
                self.imageView.image = img
                self.isPrimaryImageLoaded = true
                self.loadTask = nil

                let previewIsPortrait = img.size.height > img.size.width
                let existingThumb = ImageThumbnailCache.shared.memoryImage(forKey: thumbKey)
                let thumbNeedsHeal = (existingThumb == nil) ||
                    ((existingThumb!.size.height > existingThumb!.size.width) != previewIsPortrait)
                if thumbNeedsHeal {
                    let compactThumb = await Task.detached(priority: .utility) {
                        ImageThumbnailCache.ensureCompactUprightThumbnail(
                            img,
                            maxPixelSize: ThumbnailTier.listMaxPixelSize
                        )
                    }.value
                    ImageThumbnailCache.shared.storeListThumbnail(
                        image: compactThumb,
                        memoryKey: thumbKey,
                        dedupKey: self.item.dedupKey
                    )
                    self.onThumbnailHealed?(self.item.id)
                }

                self.onPrimaryImageLoaded?()
            } catch is CancellationError {
                // Superseded by swipe or higher-priority demand
            } catch {
                if !Task.isCancelled {
                    DebugLogger.shared.warn("Preview", "加载预览失败 (\(self.item.primaryFilename)): \(error.localizedDescription)")
                    if !self.isPrimaryImageLoaded && self.imageView.image == nil && self.isActivePage {
                        self.retryButton.isHidden = false
                    }
                }
            }
            if !Task.isCancelled {
                self.spinnerDelayTask?.cancel()
                self.spinner.stopAnimating()
                self.spinnerGlass.isHidden = true
            }
        }
        loadTask = newTask
        previousTask?.cancel()
    }
}

/// Minimal Apple Photos-style full-screen camera preview:
/// - Clean single tap toggles top bar + 54pt bottom Liquid Glass capsule toolbar.
/// - Single-row bottom bar (`勾选` · `[原片 ⌄]` popup for RAW+JPG · `导入`), zero segmented controls.
/// - Top-right `ⓘ` (or swipe up) opens a native `.medium()` file metadata sheet.
@MainActor
public final class PhotoPreviewPagerViewController: UIViewController {
    private let items: [CameraPhotoItem]
    private var currentIndex: Int
    private let source: any CameraPhotoSource
    private var preference: ImportFormatPreference
    private let isSelectedCallback: (String) -> Bool
    private let isImportedCallback: (CameraPhotoItem) -> Bool
    private let onToggleSelection: (CameraPhotoItem) -> Void
    private let onFormatPreferenceChanged: (ImportFormatPreference) -> Void
    private let onImportSingle: (CameraPhotoItem, ImportFormatPreference) async -> Bool
    private let onThumbnailHealed: ((String) -> Void)?
    private let onDismiss: (() -> Void)?
    private var hasNotifiedDismiss = false
    private var isChromeVisible = true
    private var isImportingSingle = false
    private var lastSwipeDirection: Int = 1
    private var neighborWarmTask: Task<Void, Never>?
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

    private let selectButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("preview.select"), systemImage: "circle", role: .standard, tint: .white, compact: true)
    }()

    private let formatPopupButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .capsule
        cfg.buttonSize = .small
        cfg.baseForegroundColor = .white
        cfg.baseBackgroundColor = UIColor.white.withAlphaComponent(0.18)
        cfg.indicator = .popup
        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }()

    private let importButton: UIButton = {
        LiquidGlass.makeButton(title: L10n.tr("common.import"), systemImage: "arrow.down.circle.fill", role: .prominent, tint: .systemBlue, compact: true)
    }()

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
        items: [CameraPhotoItem],
        initialIndex: Int,
        source: any CameraPhotoSource,
        preference: ImportFormatPreference,
        isSelected: @escaping (String) -> Bool,
        isImported: @escaping (CameraPhotoItem) -> Bool = { _ in false },
        onToggleSelection: @escaping (CameraPhotoItem) -> Void,
        onFormatPreferenceChanged: @escaping (ImportFormatPreference) -> Void,
        onImportSingle: @escaping (CameraPhotoItem, ImportFormatPreference) async -> Bool,
        onThumbnailHealed: ((String) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.items = items
        self.currentIndex = max(0, min(initialIndex, items.count - 1))
        self.source = source
        self.preference = preference
        self.isSelectedCallback = isSelected
        self.isImportedCallback = isImported
        self.onToggleSelection = onToggleSelection
        self.onFormatPreferenceChanged = onFormatPreferenceChanged
        self.onImportSingle = onImportSingle
        self.onThumbnailHealed = onThumbnailHealed
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var prefersStatusBarHidden: Bool {
        !isChromeVisible
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        .lightContent
    }

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        ImageThumbnailCache.shared.evictPreviewMemoryCache()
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
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "info.circle"),
            style: .plain,
            target: self,
            action: #selector(didTapInfo)
        )

        addChild(pageVC)
        view.addSubview(pageVC.view)
        pageVC.view.translatesAutoresizingMaskIntoConstraints = false
        pageVC.didMove(toParent: self)
        pageVC.dataSource = self
        pageVC.delegate = self

        let initialPage = makePageViewController(at: currentIndex, isActive: true)
        pageVC.setViewControllers([initialPage], direction: .forward, animated: false)

        view.addSubview(topDimmingView)
        view.addSubview(bottomDimmingView)
        view.addSubview(bottomCapsule)

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let barRow = UIStackView(arrangedSubviews: [selectButton, spacer, formatPopupButton, importButton])
        barRow.axis = .horizontal
        barRow.alignment = .center
        barRow.spacing = 8
        barRow.translatesAutoresizingMaskIntoConstraints = false
        bottomCapsule.contentView.addSubview(barRow)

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

            bottomCapsule.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            bottomCapsule.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            bottomCapsule.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            bottomCapsule.heightAnchor.constraint(equalToConstant: 54),

            barRow.leadingAnchor.constraint(equalTo: bottomCapsule.contentView.leadingAnchor, constant: 10),
            barRow.trailingAnchor.constraint(equalTo: bottomCapsule.contentView.trailingAnchor, constant: -10),
            barRow.centerYAnchor.constraint(equalTo: bottomCapsule.contentView.centerYAnchor)
        ])

        selectButton.addTarget(self, action: #selector(didTapSelect), for: .touchUpInside)
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
        rebuildFormatMenu()
        refreshChrome()
    }

    private func makePageViewController(at index: Int, isActive: Bool) -> PhotoPreviewPageViewController {
        let page = PhotoPreviewPageViewController(
            item: items[index],
            pageIndex: index,
            source: source,
            isActivePage: isActive
        )
        page.onSingleTap = { [weak self] in
            self?.toggleChrome()
        }
        page.onSwipeUpInfo = { [weak self] in
            self?.didTapInfo()
        }
        page.onPrimaryImageLoaded = { [weak self] in
            guard let self, self.currentIndex == index else { return }
            self.prewarmAdjacentPreviews()
        }
        page.onThumbnailHealed = { [weak self] itemID in
            self?.onThumbnailHealed?(itemID)
        }
        return page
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

    private func rebuildFormatMenu() {
        var cfg = formatPopupButton.configuration ?? .tinted()
        var attr = AttributedString(preference.shortTitle)
        attr.font = .systemFont(ofSize: 13, weight: .semibold)
        cfg.attributedTitle = attr
        formatPopupButton.configuration = cfg

        let actions = ImportFormatPreference.allCases.map { pref in
            UIAction(
                title: pref.title,
                state: (pref == preference) ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                self.preference = pref
                self.onFormatPreferenceChanged(pref)
                self.rebuildFormatMenu()
                self.refreshChrome()
            }
        }
        formatPopupButton.menu = UIMenu(title: L10n.tr("transfer_bar.format_menu_title"), children: actions)
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || (navigationController?.isBeingDismissed ?? false) {
            notifyDismissOnce()
        }
    }

    private func notifyDismissOnce() {
        neighborWarmTask?.cancel()
        neighborWarmTask = nil
        if let active = pageVC.viewControllers?.first as? PhotoPreviewPageViewController {
            active.deactivatePage()
        }
        guard !hasNotifiedDismiss else { return }
        hasNotifiedDismiss = true
        onDismiss?()
    }

    private func prewarmAdjacentPreviews() {
        neighborWarmTask?.cancel()
        let dir = (lastSwipeDirection >= 0) ? 1 : -1
        let candidateIndices = [currentIndex + dir, currentIndex - dir, currentIndex + (2 * dir)]
        var targets: [CameraPhotoItem] = []
        var seen = Set<Int>()
        for idx in candidateIndices where idx >= 0 && idx < items.count && seen.insert(idx).inserted {
            targets.append(items[idx])
        }
        guard !targets.isEmpty else { return }

        let src = source
        neighborWarmTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 40_000_000)
            for neighbor in targets {
                if Task.isCancelled { break }
                let previewKey = "lrg-\(neighbor.dedupKey)"
                if ImageThumbnailCache.shared.memoryImage(forKey: previewKey) != nil { continue }
                if let img = try? await src.loadPreviewImage(for: neighbor, priority: .previewPrewarm), !Task.isCancelled {
                    ImageThumbnailCache.shared.store(image: img, forKey: previewKey)
                }
            }
        }
    }

    @objc private func didTapClose() {
        notifyDismissOnce()
        dismiss(animated: true)
    }

    @objc private func didTapInfo() {
        guard currentIndex >= 0, currentIndex < items.count else { return }
        let item = items[currentIndex]
        let activePref = effectivePreference(for: item)

        var fileRows: [InfoSheetSection.Row] = [
            .keyValue(label: L10n.tr("preview.info.filename"), value: item.primaryFilename, monospaced: true),
            .keyValue(label: L10n.tr("preview.info.format"), value: item.format.badgeText)
        ]
        if let jpg = item.jpgResource, jpg.fileSize > 0 {
            fileRows.append(.keyValue(
                label: L10n.tr("preview.info.jpg_size"),
                value: ByteCountFormatter.string(fromByteCount: jpg.fileSize, countStyle: .file),
                monospaced: true
            ))
        }
        if let raw = item.rawResource, raw.fileSize > 0 {
            fileRows.append(.keyValue(
                label: L10n.tr("preview.info.raw_size"),
                value: ByteCountFormatter.string(fromByteCount: raw.fileSize, countStyle: .file),
                monospaced: true
            ))
        }
        if let vid = item.videoResource, vid.fileSize > 0 {
            fileRows.append(.keyValue(
                label: L10n.tr("preview.info.video_size"),
                value: ByteCountFormatter.string(fromByteCount: vid.fileSize, countStyle: .file),
                monospaced: true
            ))
        }
        if let dur = item.durationText {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.duration"), value: dur, monospaced: true))
        }
        let importBytes = item.totalBytes(for: activePref)
        if importBytes > 0 {
            fileRows.append(.keyValue(
                label: L10n.tr("preview.info.est_import_size"),
                value: ByteCountFormatter.string(fromByteCount: importBytes, countStyle: .file),
                monospaced: true
            ))
        }
        if let date = item.captureDate {
            fileRows.append(.keyValue(label: L10n.tr("preview.info.capture_time"), value: Self.fullDateFormatter.string(from: date), monospaced: true))
        }
        fileRows.append(.keyValue(label: L10n.tr("preview.info.link_type"), value: item.linkType.shortLabel))

        InfoSheetViewController.present(
            from: self,
            title: L10n.tr("preview.info.media_title"),
            sections: [InfoSheetSection(title: L10n.tr("preview.info.file_section"), rows: fileRows)],
            darkStyle: true
        )
    }

    @objc private func didTapSelect() {
        let item = items[currentIndex]
        onToggleSelection(item)
        refreshChrome()
    }

    @objc private func didTapImport() {
        neighborWarmTask?.cancel()
        neighborWarmTask = nil

        let item = items[currentIndex]
        isImportingSingle = true
        importButton.isEnabled = false
        LiquidGlass.configure(
            importButton,
            title: L10n.tr("preview.importing_short"),
            systemImage: "arrow.down.circle",
            role: .prominent,
            tint: .systemBlue,
            compact: true
        )

        let chosenPref = effectivePreference(for: item)
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.onImportSingle(item, chosenPref)
            self.isImportingSingle = false
            self.importButton.isEnabled = true
            LiquidGlass.configure(
                self.importButton,
                title: ok ? L10n.tr("preview.imported") : L10n.tr("common.retry"),
                systemImage: ok ? "checkmark.circle.fill" : "arrow.down.circle.fill",
                role: .prominent,
                tint: ok ? .systemGreen : .systemBlue,
                compact: true
            )
            if let page = self.pageVC.viewControllers?.first as? PhotoPreviewPageViewController,
               page.isPrimaryImageLoaded {
                self.prewarmAdjacentPreviews()
            }
        }
    }

    private func effectivePreference(for item: CameraPhotoItem) -> ImportFormatPreference {
        (item.format == .rawPlusJpg) ? preference : .originalAll
    }

    private func refreshChrome() {
        let item = items[currentIndex]
        let isPair = (item.format == .rawPlusJpg)
        formatPopupButton.isHidden = !isPair

        var subParts: [String] = [item.format.badgeText]
        if let dur = item.durationText, item.format == .video {
            subParts.append(dur)
        } else {
            let bytes = item.totalBytes(for: effectivePreference(for: item))
            if bytes > 0 {
                subParts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
        }
        if let date = item.captureDate {
            subParts.append(Self.formatSubtitleDate(date))
        }
        navigationItem.setAdaptiveTitle(
            "\(currentIndex + 1) / \(items.count)",
            subtitle: subParts.joined(separator: " · "),
            fallbackView: navSubtitleFallback,
            lightOnDark: true
        )

        let selected = isSelectedCallback(item.id)
        LiquidGlass.configure(
            selectButton,
            title: selected ? L10n.tr("preview.selected") : L10n.tr("preview.select"),
            systemImage: selected ? "checkmark.circle.fill" : "circle",
            role: selected ? .prominent : .standard,
            tint: selected ? .systemBlue : .white,
            compact: true
        )

        if !isImportingSingle {
            let alreadyImported = isImportedCallback(item)
            LiquidGlass.configure(
                importButton,
                title: alreadyImported ? L10n.tr("preview.imported") : L10n.tr("common.import"),
                systemImage: alreadyImported ? "checkmark.circle.fill" : "arrow.down.circle.fill",
                role: .prominent,
                tint: alreadyImported ? .systemGreen : .systemBlue,
                compact: true
            )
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
                notifyDismissOnce()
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

extension PhotoPreviewPagerViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture,
              !isImportingSingle,
              (pageVC.viewControllers?.first as? PhotoPreviewPageViewController)?.isZoomedIn != true else {
            return false
        }
        let v = dismissPanGesture.velocity(in: view)
        return v.y > 0 && abs(v.y) > abs(v.x) * 1.35
    }
}

extension PhotoPreviewPagerViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPreviewPageViewController,
              page.pageIndex > 0 else { return nil }
        return makePageViewController(at: page.pageIndex - 1, isActive: false)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPreviewPageViewController,
              page.pageIndex + 1 < items.count else { return nil }
        return makePageViewController(at: page.pageIndex + 1, isActive: false)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        if let target = pendingViewControllers.first as? PhotoPreviewPageViewController {
            target.activateAsCurrentPage()
        }
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        if completed, let page = pageViewController.viewControllers?.first as? PhotoPreviewPageViewController {
            let oldIndex = currentIndex
            if page.pageIndex != oldIndex {
                lastSwipeDirection = (page.pageIndex > oldIndex) ? 1 : -1
            }
            currentIndex = page.pageIndex

            for prev in previousViewControllers {
                if let prevPage = prev as? PhotoPreviewPageViewController, prevPage !== page {
                    prevPage.deactivatePage()
                }
            }

            page.activateAsCurrentPage()
            neighborWarmTask?.cancel()
            neighborWarmTask = nil

            refreshChrome()
            if page.isPrimaryImageLoaded {
                prewarmAdjacentPreviews()
            }
        }
    }
}

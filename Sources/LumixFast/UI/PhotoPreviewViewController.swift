import UIKit

/// Single-photo zoomable page inside `PhotoPreviewPagerViewController`.
@MainActor
final class PhotoPreviewPageViewController: UIViewController, UIScrollViewDelegate {
    let item: CameraPhotoItem
    let pageIndex: Int
    private let source: any CameraPhotoSource
    var isActivePage: Bool
    var onSingleTap: (() -> Void)?
    var onPrimaryImageLoaded: (() -> Void)?
    var onThumbnailHealed: ((String) -> Void)?
    private(set) var isPrimaryImageLoaded = false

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

    private let spinnerGlass = GlassView(style: .regular, shape: .rounded(20), interactive: false)

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.color = .white
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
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
        // Immediately abort stale downloads for swiped-past pages instead of waiting for UIPageViewController deinit!
        if !isActivePage || isBeingDismissed {
            cancelPendingLoad()
        }
    }

    /// Promotes this page to the #1 active foreground preview (joining & boosting any in-flight prewarm).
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

    @objc private func handleSingleTap() {
        onSingleTap?()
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

        // Instant RAM hits on MainActor (0ms)
        if let cachedLarge = ImageThumbnailCache.shared.memoryImage(forKey: previewKey) {
            cancelPendingLoad()
            imageView.image = cachedLarge
            isPrimaryImageLoaded = true
            onPrimaryImageLoaded?()
            return
        }
        if imageView.image == nil {
            if let cachedThumb = ImageThumbnailCache.shared.memoryImage(forKey: thumbKey) {
                imageView.image = cachedThumb
            } else {
                // Disk LRU instant placeholder (~1ms) eliminates black flash when swiping to off-RAM photos!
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

        // Delay spinner by 220ms ONLY for the active foreground page (USB ~20-180ms finishes with ZERO spinner flash!)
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

        // Start the promoted task FIRST before cancelling any older lower-priority task so
        // `InFlightImageCoalescer` keeps the active socket/USB read alive and seamlessly boosts it!
        let previousTask = loadTask
        currentLoadPriority = priority

        let newTask = Task(priority: priority >= .activePreview ? .userInitiated : .utility) { [weak self] in
            guard let self else { return }
            do {
                let img = try await self.source.loadPreviewImage(for: self.item, priority: priority)
                guard !Task.isCancelled else { return }
                // Tier 2 preview stays in volatile RAM ONLY (dedicated previewMemoryCache — never evicts grid thumbs!)
                ImageThumbnailCache.shared.store(image: img, forKey: previewKey)
                self.imageView.image = img
                self.isPrimaryImageLoaded = true
                self.loadTask = nil

                // Self-heal portrait thumbnail orientation in RAM + Disk cache if camera's tiny DT thumb lacked EXIF orientation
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

/// Full-screen Liquid Glass UIKit pager preview with default-collapsed glass pill,
/// expandable glass HUD, format selector, and 1-tap direct import.
@MainActor
public final class PhotoPreviewPagerViewController: UIViewController {
    private let items: [CameraPhotoItem]
    private var currentIndex: Int
    private let source: any CameraPhotoSource
    private var preference: ImportFormatPreference
    private let isSelectedCallback: (String) -> Bool
    private let onToggleSelection: (CameraPhotoItem) -> Void
    private let onFormatPreferenceChanged: (ImportFormatPreference) -> Void
    private let onImportSingle: (CameraPhotoItem, ImportFormatPreference) async -> Bool
    private let onThumbnailHealed: ((String) -> Void)?
    private let onDismiss: (() -> Void)?
    private var hasNotifiedDismiss = false
    private var isPanelExpanded = false
    private var lastSwipeDirection: Int = 1 // +1 forward, -1 backward
    private var neighborWarmTask: Task<Void, Never>?

    private let pageVC = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: [.interPageSpacing: 16]
    )

    private let topDimmingView = DimmingGradientView(edge: .top, color: .black, maxAlpha: 0.54)
    private let bottomDimmingView = DimmingGradientView(edge: .bottom, color: .black, maxAlpha: 0.64)

    // Default-collapsed Liquid Glass pill floating unobtrusively at the bottom
    private let collapsedPillGlass = GlassView(style: .regular, shape: .capsule, interactive: true)

    private let collapsedPillButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .white
        cfg.image = UIImage(systemName: "chevron.up")
        cfg.imagePlacement = .trailing
        cfg.imagePadding = 6
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 14)
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    // Expanded Liquid Glass HUD card
    private let bottomGlass = GlassView(style: .regular, shape: .rounded(26), interactive: false)

    private let metadataLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        l.textColor = .white
        l.numberOfLines = 2
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let collapsePanelButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = UIColor.white.withAlphaComponent(0.85)
        cfg.image = UIImage(systemName: "chevron.down.circle.fill")
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let formatControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ImportFormatPreference.allCases.map(\.title))
        sc.overrideUserInterfaceStyle = .dark
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let selectButton: UIButton = {
        LiquidGlass.makeButton(
            title: L10n.tr("preview.select"),
            systemImage: "circle",
            role: .standard,
            tint: .white
        )
    }()

    private let importButton: UIButton = {
        LiquidGlass.makeButton(
            title: L10n.tr("preview.import_single"),
            systemImage: "arrow.down.circle.fill",
            role: .prominent,
            tint: .systemBlue
        )
    }()

    private static let dateFormatter: DateFormatter = {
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

        let initialPage = makePageViewController(at: currentIndex, isActive: true)
        pageVC.setViewControllers([initialPage], direction: .forward, animated: false)

        view.addSubview(topDimmingView)
        view.addSubview(bottomDimmingView)
        view.addSubview(bottomGlass)
        view.addSubview(collapsedPillGlass)
        collapsedPillGlass.contentView.addSubview(collapsedPillButton)

        let headerRow = UIStackView(arrangedSubviews: [metadataLabel, collapsePanelButton])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 8

        let btnRow = UIStackView(arrangedSubviews: [selectButton, importButton])
        btnRow.axis = .horizontal
        btnRow.spacing = 10
        btnRow.distribution = .fillEqually
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        let containerStack = UIStackView(arrangedSubviews: [headerRow, formatControl, btnRow])
        containerStack.axis = .vertical
        containerStack.spacing = 10
        containerStack.translatesAutoresizingMaskIntoConstraints = false
        bottomGlass.contentView.addSubview(containerStack)

        // Default collapsed: show only tiny floating Liquid Glass pill
        bottomGlass.isHidden = true
        bottomGlass.alpha = 0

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
            bottomDimmingView.heightAnchor.constraint(equalToConstant: 180),

            collapsedPillGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            collapsedPillGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            collapsedPillGlass.heightAnchor.constraint(equalToConstant: 38),

            collapsedPillButton.topAnchor.constraint(equalTo: collapsedPillGlass.contentView.topAnchor),
            collapsedPillButton.leadingAnchor.constraint(equalTo: collapsedPillGlass.contentView.leadingAnchor),
            collapsedPillButton.trailingAnchor.constraint(equalTo: collapsedPillGlass.contentView.trailingAnchor),
            collapsedPillButton.bottomAnchor.constraint(equalTo: collapsedPillGlass.contentView.bottomAnchor),

            bottomGlass.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            bottomGlass.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            bottomGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),

            containerStack.topAnchor.constraint(equalTo: bottomGlass.contentView.topAnchor, constant: 14),
            containerStack.leadingAnchor.constraint(equalTo: bottomGlass.contentView.leadingAnchor, constant: 16),
            containerStack.trailingAnchor.constraint(equalTo: bottomGlass.contentView.trailingAnchor, constant: -16),
            containerStack.bottomAnchor.constraint(equalTo: bottomGlass.contentView.bottomAnchor, constant: -14),
            btnRow.heightAnchor.constraint(equalToConstant: 44)
        ])

        collapsedPillButton.addTarget(self, action: #selector(didTapExpandPanel), for: .touchUpInside)
        collapsePanelButton.addTarget(self, action: #selector(didTapCollapsePanel), for: .touchUpInside)
        formatControl.selectedSegmentIndex = preference.rawValue
        formatControl.addTarget(self, action: #selector(didChangeFormat), for: .valueChanged)
        selectButton.addTarget(self, action: #selector(didTapSelect), for: .touchUpInside)
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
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
            guard let self else { return }
            self.setPanelExpanded(!self.isPanelExpanded, animated: true)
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

    @objc private func didTapExpandPanel() {
        setPanelExpanded(true, animated: true)
    }

    @objc private func didTapCollapsePanel() {
        setPanelExpanded(false, animated: true)
    }

    private func setPanelExpanded(_ expanded: Bool, animated: Bool) {
        guard isPanelExpanded != expanded else { return }
        isPanelExpanded = expanded

        if expanded {
            bottomGlass.isHidden = false
            bottomGlass.transform = CGAffineTransform(translationX: 0, y: 18).scaledBy(x: 0.96, y: 0.96)
        } else {
            collapsedPillGlass.isHidden = false
            collapsedPillGlass.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        }

        let animations: () -> Void = {
            self.bottomGlass.alpha = expanded ? 1.0 : 0.0
            self.bottomGlass.transform = expanded ? .identity : CGAffineTransform(translationX: 0, y: 18).scaledBy(x: 0.96, y: 0.96)
            self.collapsedPillGlass.alpha = expanded ? 0.0 : 1.0
            self.collapsedPillGlass.transform = expanded ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
        }
        let completion: (Bool) -> Void = { _ in
            self.bottomGlass.isHidden = !expanded
            self.collapsedPillGlass.isHidden = expanded
        }

        if animated {
            UIView.animate(
                withDuration: 0.34,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction],
                animations: animations,
                completion: completion
            )
        } else {
            animations()
            completion(true)
        }
    }

    @objc private func didChangeFormat() {
        if let next = ImportFormatPreference(rawValue: formatControl.selectedSegmentIndex) {
            preference = next
            onFormatPreferenceChanged(next)
            refreshChrome()
        }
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

    /// Quietly pre-warms neighbor previews in swipe-direction-first order (`+dir`, `-dir`, `+2*dir`)
    /// at `.previewPrewarm` priority ONLY AFTER the currently displayed photo is rendered!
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

    @objc private func didTapSelect() {
        let item = items[currentIndex]
        onToggleSelection(item)
        refreshChrome()
    }

    @objc private func didTapImport() {
        // Immediately yield all background neighbor prewarms so single-photo import claims 100% bandwidth!
        neighborWarmTask?.cancel()
        neighborWarmTask = nil

        let item = items[currentIndex]
        importButton.isEnabled = false
        LiquidGlass.configure(
            importButton,
            title: L10n.tr("preview.importing"),
            systemImage: "arrow.down.circle",
            role: .prominent,
            tint: .systemBlue
        )

        let chosenPref = effectivePreference(for: item)
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.onImportSingle(item, chosenPref)
            self.importButton.isEnabled = true
            LiquidGlass.configure(
                self.importButton,
                title: ok ? L10n.tr("preview.imported") : L10n.tr("preview.retry_import"),
                systemImage: ok ? "checkmark.circle.fill" : "arrow.down.circle.fill",
                role: .prominent,
                tint: ok ? .systemGreen : .systemBlue
            )
            if let page = self.pageVC.viewControllers?.first as? PhotoPreviewPageViewController,
               page.isPrimaryImageLoaded {
                self.prewarmAdjacentPreviews()
            }
        }
    }

    private func effectivePreference(for item: CameraPhotoItem) -> ImportFormatPreference {
        if item.format == .rawPlusJpg {
            return preference
        }
        return .originalAll
    }

    private func refreshChrome() {
        let item = items[currentIndex]
        title = "\(currentIndex + 1) / \(items.count)"

        let isPair = (item.format == .rawPlusJpg)
        formatControl.isHidden = !isPair
        formatControl.selectedSegmentIndex = preference.rawValue

        let activePref = effectivePreference(for: item)
        var lines: [String] = []
        let sizeStr = ByteCountFormatter.string(fromByteCount: item.totalBytes(for: activePref), countStyle: .file)
        lines.append("\(item.primaryFilename)  [\(item.format.badgeText)]  \(sizeStr)")
        if let date = item.captureDate {
            lines.append(Self.dateFormatter.string(from: date))
        }
        metadataLabel.text = lines.joined(separator: "\n")

        let selected = isSelectedCallback(item.id)
        var pillCfg = collapsedPillButton.configuration
        let checkMark = selected ? "✓ " : ""
        var pillAttr = AttributedString("\(checkMark)\(item.format.badgeText) · \(sizeStr)")
        pillAttr.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        pillCfg?.attributedTitle = pillAttr
        collapsedPillButton.configuration = pillCfg

        LiquidGlass.configure(
            selectButton,
            title: selected ? L10n.tr("preview.selected") : L10n.tr("preview.select"),
            systemImage: selected ? "checkmark.circle.fill" : "circle",
            role: selected ? .prominent : .standard,
            tint: selected ? .systemBlue : .white
        )

        let importTitle = isPair
            ? L10n.tr("preview.import_format", activePref.title)
            : L10n.tr("preview.import_format", item.format.badgeText)
        LiquidGlass.configure(
            importButton,
            title: importTitle,
            systemImage: "arrow.down.circle.fill",
            role: .prominent,
            tint: .systemBlue
        )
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
        // The moment the user starts swiping toward a neighbor page, promote it to `.activePreview`
        // BEFORE the swipe animation even completes (joining any in-flight prewarm seamlessly!).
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

            // Deactivate departed pages first so stale sockets close immediately
            for prev in previousViewControllers {
                if let prevPage = prev as? PhotoPreviewPageViewController, prevPage !== page {
                    prevPage.deactivatePage()
                }
            }

            // Activate the newly visible page BEFORE cancelling `neighborWarmTask` so if the new page
            // was already mid-prewarm, `InFlightImageCoalescer` keeps that download running uninterrupted!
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

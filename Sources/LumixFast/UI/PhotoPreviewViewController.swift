import UIKit

/// Single-photo zoomable page inside `PhotoPreviewPagerViewController`.
@MainActor
final class PhotoPreviewPageViewController: UIViewController, UIScrollViewDelegate {
    let item: CameraPhotoItem
    let pageIndex: Int
    private let source: any CameraPhotoSource
    var onSingleTap: (() -> Void)?
    var onPrimaryImageLoaded: (() -> Void)?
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

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .large)
        ai.color = .white
        ai.hidesWhenStopped = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    nonisolated(unsafe) private var spinnerDelayTask: Task<Void, Never>?

    init(item: CameraPhotoItem, pageIndex: Int, source: any CameraPhotoSource) {
        self.item = item
        self.pageIndex = pageIndex
        self.source = source
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
        spinnerDelayTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        scrollView.delegate = self

        view.addSubview(scrollView)
        scrollView.addSubview(imageView)
        view.addSubview(spinner)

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

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        loadPreviewImage()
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

    private func loadPreviewImage() {
        let thumbKey = "\(item.linkType.shortLabel)-tn-\(item.dedupKey)"
        let previewKey = "\(item.linkType.shortLabel)-lrg-\(item.dedupKey)"

        // Instant RAM hits on MainActor (0ms)
        if let cachedLarge = ImageThumbnailCache.shared.memoryImage(forKey: previewKey) {
            imageView.image = cachedLarge
            isPrimaryImageLoaded = true
            onPrimaryImageLoaded?()
            return
        }
        if let cachedThumb = ImageThumbnailCache.shared.memoryImage(forKey: thumbKey) {
            imageView.image = cachedThumb
        }

        // Delay spinner by 220ms: USB loads (~20-180ms) finish with ZERO spinner flash, feeling like native Photos!
        spinnerDelayTask?.cancel()
        spinnerDelayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self else { return }
            self.spinner.startAnimating()
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let img = try await self.source.loadPreviewImage(for: self.item)
                guard !Task.isCancelled else { return }
                ImageThumbnailCache.shared.store(image: img, forKey: previewKey)
                self.imageView.image = img
                self.isPrimaryImageLoaded = true
                self.onPrimaryImageLoaded?()
            } catch {
                DebugLogger.shared.warn("Preview", "加载预览失败 (\(self.item.primaryFilename)): \(error.localizedDescription)")
            }
            self.spinnerDelayTask?.cancel()
            self.spinner.stopAnimating()
        }
    }
}

/// Full-screen UIKit pager preview with metadata pill, selection toggle, and 1-tap direct import.
@MainActor
public final class PhotoPreviewPagerViewController: UIViewController {
    private let items: [CameraPhotoItem]
    private var currentIndex: Int
    private let source: any CameraPhotoSource
    private var preference: ImportFormatPreference
    private var isSelectedCallback: (String) -> Bool
    private var onToggleSelection: (CameraPhotoItem) -> Void
    private var onFormatPreferenceChanged: (ImportFormatPreference) -> Void
    private var onImportSingle: (CameraPhotoItem, ImportFormatPreference) async -> Bool
    private var onDismiss: (() -> Void)?
    private var hasNotifiedDismiss = false
    private var isPanelExpanded = false
    nonisolated(unsafe) private var neighborWarmTask: Task<Void, Never>?

    private let pageVC = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 20])

    /// Compact pill shown by default so the photo is never obscured.
    private let collapsedPillButton: UIButton = {
        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.62)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        cfg.image = UIImage(systemName: "chevron.up")
        cfg.imagePlacement = .trailing
        cfg.imagePadding = 6
        cfg.title = "信息与导入"
        let b = UIButton(configuration: cfg)
        b.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        b.layer.borderWidth = 0.75
        b.layer.cornerRadius = 18
        b.clipsToBounds = true
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let collapsePanelButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = UIColor.white.withAlphaComponent(0.82)
        cfg.image = UIImage(systemName: "chevron.down.circle.fill")
        cfg.title = "收起"
        cfg.imagePadding = 4
        cfg.buttonSize = .mini
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let metadataLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        l.textColor = .white
        l.numberOfLines = 2
        l.textAlignment = .left
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let formatControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ImportFormatPreference.allCases.map(\.title))
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let bottomBar: UIVisualEffectView = {
        let v = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        v.layer.cornerRadius = 16
        v.clipsToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let selectButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.baseForegroundColor = .white
        cfg.baseBackgroundColor = .white
        cfg.cornerStyle = .medium
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let importButton: UIButton = {
        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = .systemBlue
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .medium
        cfg.title = "导入这张"
        cfg.image = UIImage(systemName: "arrow.down.circle.fill")
        cfg.imagePadding = 6
        let b = UIButton(configuration: cfg)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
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

        let initialPage = makePageViewController(at: currentIndex)
        pageVC.setViewControllers([initialPage], direction: .forward, animated: false)

        view.addSubview(bottomBar)
        view.addSubview(collapsedPillButton)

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
        bottomBar.contentView.addSubview(containerStack)

        // Default collapsed: hide full panel, show tiny unobtrusive pill
        bottomBar.isHidden = true
        bottomBar.alpha = 0

        NSLayoutConstraint.activate([
            pageVC.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageVC.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageVC.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageVC.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            collapsedPillButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            collapsedPillButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            collapsedPillButton.heightAnchor.constraint(equalToConstant: 36),

            bottomBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            bottomBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            bottomBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),

            containerStack.topAnchor.constraint(equalTo: bottomBar.contentView.topAnchor, constant: 12),
            containerStack.leadingAnchor.constraint(equalTo: bottomBar.contentView.leadingAnchor, constant: 14),
            containerStack.trailingAnchor.constraint(equalTo: bottomBar.contentView.trailingAnchor, constant: -14),
            containerStack.bottomAnchor.constraint(equalTo: bottomBar.contentView.bottomAnchor, constant: -12),
            btnRow.heightAnchor.constraint(equalToConstant: 40)
        ])

        collapsedPillButton.addTarget(self, action: #selector(didTapExpandPanel), for: .touchUpInside)
        collapsePanelButton.addTarget(self, action: #selector(didTapCollapsePanel), for: .touchUpInside)
        formatControl.selectedSegmentIndex = preference.rawValue
        formatControl.addTarget(self, action: #selector(didChangeFormat), for: .valueChanged)
        selectButton.addTarget(self, action: #selector(didTapSelect), for: .touchUpInside)
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
        refreshChrome()
    }

    private func makePageViewController(at index: Int) -> PhotoPreviewPageViewController {
        let page = PhotoPreviewPageViewController(item: items[index], pageIndex: index, source: source)
        page.onSingleTap = { [weak self] in
            guard let self else { return }
            self.setPanelExpanded(!self.isPanelExpanded, animated: true)
        }
        page.onPrimaryImageLoaded = { [weak self] in
            guard let self, self.currentIndex == index else { return }
            self.prewarmAdjacentPreviews()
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
            bottomBar.isHidden = false
            bottomBar.transform = CGAffineTransform(translationX: 0, y: 18)
        } else {
            collapsedPillButton.isHidden = false
        }

        let animations: () -> Void = {
            self.bottomBar.alpha = expanded ? 1.0 : 0.0
            self.bottomBar.transform = expanded ? .identity : CGAffineTransform(translationX: 0, y: 18)
            self.collapsedPillButton.alpha = expanded ? 0.0 : 1.0
        }
        let completion: (Bool) -> Void = { _ in
            self.bottomBar.isHidden = !expanded
            self.collapsedPillButton.isHidden = expanded
        }

        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut], animations: animations, completion: completion)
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
        guard !hasNotifiedDismiss else { return }
        hasNotifiedDismiss = true
        onDismiss?()
    }

    /// Quietly pre-warms immediate neighbor previews (+1 / -1) into volatile RAM so swiping feels 0ms instant.
    private func prewarmAdjacentPreviews() {
        neighborWarmTask?.cancel()
        var targets: [CameraPhotoItem] = []
        if currentIndex + 1 < items.count { targets.append(items[currentIndex + 1]) }
        if currentIndex - 1 >= 0 { targets.append(items[currentIndex - 1]) }
        guard !targets.isEmpty else { return }

        let src = source
        neighborWarmTask = Task(priority: .utility) {
            // Only runs AFTER the active photo has already finished rendering on screen!
            try? await Task.sleep(nanoseconds: 120_000_000)
            for neighbor in targets {
                if Task.isCancelled { break }
                let previewKey = "\(neighbor.linkType.shortLabel)-lrg-\(neighbor.dedupKey)"
                if ImageThumbnailCache.shared.memoryImage(forKey: previewKey) != nil { continue }
                if let img = try? await src.loadPreviewImage(for: neighbor), !Task.isCancelled {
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
        let item = items[currentIndex]
        importButton.isEnabled = false
        var cfg = importButton.configuration
        cfg?.title = "正在导入..."
        importButton.configuration = cfg

        let chosenPref = effectivePreference(for: item)
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.onImportSingle(item, chosenPref)
            self.importButton.isEnabled = true
            var updated = self.importButton.configuration
            updated?.title = ok ? "已导入 ✓" : "重试导入"
            updated?.baseBackgroundColor = ok ? .systemGreen : .systemBlue
            self.importButton.configuration = updated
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
        pillCfg?.title = "\(checkMark)\(item.format.badgeText) · \(sizeStr)"
        collapsedPillButton.configuration = pillCfg

        var selCfg = selectButton.configuration
        selCfg?.title = selected ? "已勾选" : "勾选"
        selCfg?.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle")
        selCfg?.imagePadding = 6
        selectButton.configuration = selCfg

        var impCfg = importButton.configuration
        if isPair {
            impCfg?.title = "导入 \(activePref.title)"
        } else {
            impCfg?.title = "导入 \(item.format.badgeText)"
        }
        impCfg?.baseBackgroundColor = .systemBlue
        importButton.configuration = impCfg
    }
}

extension PhotoPreviewPagerViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPreviewPageViewController,
              page.pageIndex > 0 else { return nil }
        let idx = page.pageIndex - 1
        return makePageViewController(at: idx)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPreviewPageViewController,
              page.pageIndex + 1 < items.count else { return nil }
        let idx = page.pageIndex + 1
        return makePageViewController(at: idx)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        if completed, let page = pageViewController.viewControllers?.first as? PhotoPreviewPageViewController {
            neighborWarmTask?.cancel()
            neighborWarmTask = nil
            currentIndex = page.pageIndex
            refreshChrome()
            if page.isPrimaryImageLoaded {
                prewarmAdjacentPreviews()
            }
        }
    }
}

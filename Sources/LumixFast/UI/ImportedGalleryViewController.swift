import Photos
import UIKit

/// LUMIX Lab-inspired Library page displaying photos already imported from the camera into the iPhone,
/// grouped by shooting date, with top-right `RAW` / `RAW+JPG` badges, format filters, and full-screen EXIF preview.
@MainActor
public final class ImportedGalleryViewController: UIViewController {
    private struct DateSection: Hashable {
        let key: String
        let title: String
        let items: [ImportedPhotoItem]
    }

    /// Optional callback invoked when the user taps "去相机页导入" from the empty state.
    public var onRequestSwitchToCameraTab: (() -> Void)?

    // MARK: - State

    private var activeScope: ImportedPhotoScope = .allImported
    private var activeFilter: ImportedPhotoFilter = .all
    private var allItems: [ImportedPhotoItem] = []
    private var filteredItems: [ImportedPhotoItem] = []
    private var sections: [DateSection] = []
    private var itemsByID: [String: ImportedPhotoItem] = [:]
    private var selectedIDs: Set<String> = []
    private var isSelectionMode = false
    private var isActionBarShown = false
    private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    private let imageManager = PHCachingImageManager()
    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    nonisolated(unsafe) private var debouncedReloadTask: Task<Void, Never>?
    private var needsReloadOnAppear = false
    nonisolated(unsafe) private var didRegisterPhotoObserver = false
    nonisolated(unsafe) private var importObserver: (any NSObjectProtocol)?

    private let haptic = UISelectionFeedbackGenerator()
    private let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - Liquid Glass UI Hierarchy

    private let backdropView = AmbientBackdropView()
    private let topScrim = ScrollEdgeScrimView(edge: .top)
    private let bottomScrim = ScrollEdgeScrimView(edge: .bottom)

    private let floatingHeaderStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let filterControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ImportedPhotoFilter.allCases.map(\.title))
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let summaryRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.alignment = .center
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let loadingSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        return ai
    }()

    private let summaryLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        l.textColor = .secondaryLabel
        return l
    }()

    private let scopeBadgeLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 11.5, weight: .semibold)
        l.textColor = .systemBlue
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }()

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private let refreshControl = UIRefreshControl()

    // Empty / permission state card
    private let emptyStateView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let emptyCardGlass = GlassView(style: .regular, shape: .rounded(28), interactive: false)

    private let emptyIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 40, weight: .medium)
        let iv = UIImageView(image: UIImage(systemName: "photo.stack", withConfiguration: cfg))
        iv.tintColor = .systemBlue
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let emptyTitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 18, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        return l
    }()

    private let emptySubtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.numberOfLines = 0
        return l
    }()

    private let emptyPrimaryButton: UIButton = {
        let b = LiquidGlass.makeButton(title: "去相机页导入", systemImage: "camera.fill", role: .prominent, tint: .systemBlue)
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let emptySecondaryButton: UIButton = {
        let b = LiquidGlass.makeButton(title: "查看系统全部照片", systemImage: "photo.on.rectangle.angled", role: .standard, tint: .label, compact: true)
        b.isHidden = true
        return b
    }()

    // Floating Liquid Glass batch selection action dock
    private let selectionActionGlass = GlassView(style: .regular, shape: .capsule, interactive: false)

    private let selectionCountLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let batchShareButton: UIButton = {
        let b = LiquidGlass.makeButton(title: "分享", systemImage: "square.and.arrow.up", role: .prominent, tint: .systemBlue, compact: true)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }()

    private let batchDeleteButton: UIButton = {
        let b = LiquidGlass.makeButton(title: "删除", systemImage: "trash", role: .standard, tint: .systemRed, compact: true)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }()

    private static let sameYearDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f
    }()

    private static let otherYearDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - Lifecycle

    deinit {
        loadTask?.cancel()
        debouncedReloadTask?.cancel()
        if let importObserver {
            NotificationCenter.default.removeObserver(importObserver)
        }
        if didRegisterPhotoObserver {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = activeScope.title
        view.backgroundColor = .systemBackground

        setupNavigationBar()
        setupCollectionView()
        setupLayout()
        setupBindings()

        importObserver = NotificationCenter.default.addObserver(
            forName: PhotoLibraryImporter.didImportAssetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleExternalLibraryReload()
            }
        }

        requestAuthorizationAndLoad(promptIfNotDetermined: false)
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let latestAuth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if latestAuth != authStatus {
            authStatus = latestAuth
        }
        if authStatus == .notDetermined {
            requestAuthorizationAndLoad(promptIfNotDetermined: true)
        } else if authStatus == .authorized || authStatus == .limited {
            registerPhotoObserverIfNeeded()
            if needsReloadOnAppear || allItems.isEmpty {
                needsReloadOnAppear = false
                reloadLibrary()
            }
        } else {
            updateEmptyStateUI()
        }
    }

    /// Defers PhotoKit reloads when the Imported tab is off-screen so batch transfers on the Camera tab
    /// never trigger expensive background `PHAssetResource` scans, and debounces rapid updates when visible.
    private func scheduleExternalLibraryReload() {
        guard isViewLoaded, view.window != nil else {
            needsReloadOnAppear = true
            return
        }
        debouncedReloadTask?.cancel()
        debouncedReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, self.view.window != nil else { return }
            self.needsReloadOnAppear = false
            self.reloadLibrary()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let topInset = max(0, floatingHeaderStack.frame.maxY - view.safeAreaInsets.top + 10)
        let bottomInset: CGFloat = isActionBarShown ? 82 : 16

        let topChanged = abs(collectionView.contentInset.top - topInset) > 0.5
        let bottomChanged = abs(collectionView.contentInset.bottom - bottomInset) > 0.5
        if topChanged || bottomChanged {
            let wasAtTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 2
            collectionView.contentInset.top = topInset
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.top = topInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
            if topChanged && wasAtTop {
                collectionView.contentOffset.y = -collectionView.adjustedContentInset.top
            }
        }
    }

    // MARK: - Setup

    private func setupNavigationBar() {
        LiquidGlass.configureNavigationBar(navigationController?.navigationBar)
        rebuildScopeMenu()
        updateNavRightButtons()
    }

    private func rebuildScopeMenu() {
        let actions = ImportedPhotoScope.allCases.map { scope in
            UIAction(
                title: scope.title,
                subtitle: scope.subtitle,
                image: UIImage(systemName: scope.systemImage),
                state: (scope == activeScope) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeScope != scope else { return }
                self.activeScope = scope
                self.title = scope.title
                self.selectedIDs.removeAll()
                self.isSelectionMode = false
                self.rebuildScopeMenu()
                self.updateNavRightButtons()
                self.refreshSelectionActionBar()
                self.reloadLibrary()
            }
        }

        let menu = UIMenu(title: "图库来源", children: actions)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "square.stack"),
            menu: menu
        )
        scopeBadgeLabel.text = activeScope.title
    }

    private func updateNavRightButtons() {
        let selectBtn = UIBarButtonItem(
            title: isSelectionMode ? "完成" : "选择",
            style: isSelectionMode ? .done : .plain,
            target: self,
            action: #selector(didTapToggleSelectionMode)
        )
        let refreshBtn = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            style: .plain,
            target: self,
            action: #selector(didTapRefresh)
        )
        navigationItem.rightBarButtonItems = [selectBtn, refreshBtn]
    }

    private func setupCollectionView() {
        let layout = UICollectionViewCompositionalLayout { _, env in
            let width = env.container.effectiveContentSize.width
            let columns: Int = width >= 410 ? 4 : 3
            let spacing: CGFloat = 5
            let fraction = 1.0 / CGFloat(columns)

            let itemSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(fraction),
                heightDimension: .fractionalHeight(1.0)
            )
            let item = NSCollectionLayoutItem(layoutSize: itemSize)

            let groupSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .fractionalWidth(fraction)
            )
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: groupSize, subitems: [item])
            group.interItemSpacing = .fixed(spacing)

            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 16, trailing: 8)

            let headerSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .absolute(30)
            )
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: headerSize,
                elementKind: UICollectionView.elementKindSectionHeader,
                alignment: .top
            )
            section.boundarySupplementaryItems = [header]
            return section
        }

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(ImportedPhotoCell.self, forCellWithReuseIdentifier: ImportedPhotoCell.reuseIdentifier)
        collectionView.register(
            ImportedSectionHeaderView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: ImportedSectionHeaderView.reuseIdentifier
        )
        collectionView.delegate = self
        collectionView.alwaysBounceVertical = true
        collectionView.refreshControl = refreshControl
        LiquidGlass.hideSystemTopEdgeEffect(of: collectionView)
        refreshControl.addTarget(self, action: #selector(didPullRefresh), for: .valueChanged)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        collectionView.addGestureRecognizer(longPress)

        dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { [weak self] cv, indexPath, itemID in
            guard let cell = cv.dequeueReusableCell(
                withReuseIdentifier: ImportedPhotoCell.reuseIdentifier,
                for: indexPath
            ) as? ImportedPhotoCell,
                  let self,
                  let item = self.itemsByID[itemID] else {
                return UICollectionViewCell()
            }
            let targetSize = self.thumbnailTargetSize()
            cell.configure(
                with: item,
                targetSize: targetSize,
                imageManager: self.imageManager,
                isSelectionMode: self.isSelectionMode,
                isItemSelected: self.selectedIDs.contains(item.id)
            )
            return cell
        }

        dataSource.supplementaryViewProvider = { [weak self] cv, kind, indexPath in
            guard kind == UICollectionView.elementKindSectionHeader,
                  let header = cv.dequeueReusableSupplementaryView(
                      ofKind: kind,
                      withReuseIdentifier: ImportedSectionHeaderView.reuseIdentifier,
                      for: indexPath
                  ) as? ImportedSectionHeaderView,
                  let self,
                  indexPath.section < self.sections.count else {
                return UICollectionReusableView()
            }
            let section = self.sections[indexPath.section]
            header.configure(title: section.title, count: section.items.count)
            return header
        }
    }

    private func setupLayout() {
        view.addSubview(backdropView)
        view.addSubview(collectionView)
        view.addSubview(emptyStateView)
        view.addSubview(topScrim)
        view.addSubview(bottomScrim)
        view.addSubview(floatingHeaderStack)
        view.addSubview(selectionActionGlass)

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryRow.addArrangedSubview(loadingSpinner)
        summaryRow.addArrangedSubview(summaryLabel)
        summaryRow.addArrangedSubview(spacer)
        summaryRow.addArrangedSubview(scopeBadgeLabel)

        floatingHeaderStack.addArrangedSubview(filterControl)
        floatingHeaderStack.addArrangedSubview(summaryRow)

        let emptyStack = UIStackView(arrangedSubviews: [
            emptyIconView,
            emptyTitleLabel,
            emptySubtitleLabel,
            emptyPrimaryButton,
            emptySecondaryButton
        ])
        emptyStack.axis = .vertical
        emptyStack.alignment = .center
        emptyStack.spacing = 12
        emptyStack.setCustomSpacing(20, after: emptySubtitleLabel)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyCardGlass.contentView.addSubview(emptyStack)
        emptyStateView.addSubview(emptyCardGlass)

        let actionSpacer = UIView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionRow = UIStackView(arrangedSubviews: [selectionCountLabel, actionSpacer, batchShareButton, batchDeleteButton])
        actionRow.axis = .horizontal
        actionRow.alignment = .center
        actionRow.spacing = 10
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        selectionActionGlass.contentView.addSubview(actionRow)
        selectionActionGlass.isHidden = true

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topScrim.topAnchor.constraint(equalTo: view.topAnchor),
            topScrim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topScrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topScrim.bottomAnchor.constraint(equalTo: floatingHeaderStack.bottomAnchor, constant: 28),

            bottomScrim.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32),
            bottomScrim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomScrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomScrim.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            floatingHeaderStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            floatingHeaderStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            floatingHeaderStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            summaryRow.heightAnchor.constraint(equalToConstant: 24),

            emptyStateView.topAnchor.constraint(equalTo: floatingHeaderStack.bottomAnchor, constant: 12),
            emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),

            emptyCardGlass.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyCardGlass.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -12),
            emptyCardGlass.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor),
            emptyCardGlass.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor),
            emptyCardGlass.widthAnchor.constraint(lessThanOrEqualToConstant: 360),

            emptyStack.topAnchor.constraint(equalTo: emptyCardGlass.contentView.topAnchor, constant: 28),
            emptyStack.leadingAnchor.constraint(equalTo: emptyCardGlass.contentView.leadingAnchor, constant: 24),
            emptyStack.trailingAnchor.constraint(equalTo: emptyCardGlass.contentView.trailingAnchor, constant: -24),
            emptyStack.bottomAnchor.constraint(equalTo: emptyCardGlass.contentView.bottomAnchor, constant: -26),
            emptyPrimaryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 210),

            selectionActionGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            selectionActionGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            selectionActionGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            selectionActionGlass.heightAnchor.constraint(equalToConstant: 56),

            actionRow.leadingAnchor.constraint(equalTo: selectionActionGlass.contentView.leadingAnchor, constant: 18),
            actionRow.trailingAnchor.constraint(equalTo: selectionActionGlass.contentView.trailingAnchor, constant: -12),
            actionRow.centerYAnchor.constraint(equalTo: selectionActionGlass.contentView.centerYAnchor)
        ])
    }

    private func setupBindings() {
        filterControl.addTarget(self, action: #selector(didChangeFilter), for: .valueChanged)
        emptyPrimaryButton.addTarget(self, action: #selector(didTapEmptyPrimary), for: .touchUpInside)
        emptySecondaryButton.addTarget(self, action: #selector(didTapEmptySecondary), for: .touchUpInside)
        batchShareButton.addTarget(self, action: #selector(didTapBatchShare), for: .touchUpInside)
        batchDeleteButton.addTarget(self, action: #selector(didTapBatchDelete), for: .touchUpInside)
    }

    // MARK: - Loading & Authorization

    private func requestAuthorizationAndLoad(promptIfNotDetermined: Bool) {
        authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if authStatus == .authorized || authStatus == .limited {
            registerPhotoObserverIfNeeded()
            reloadLibrary()
            return
        }
        guard promptIfNotDetermined, authStatus == .notDetermined else {
            updateEmptyStateUI()
            return
        }
        Task { [weak self] in
            let status = await PhotoLibraryImporter.shared.requestReadWriteAuthorization()
            guard let self else { return }
            self.authStatus = status
            if status == .authorized || status == .limited {
                self.registerPhotoObserverIfNeeded()
                self.reloadLibrary()
            } else {
                self.updateEmptyStateUI()
            }
        }
    }

    private func registerPhotoObserverIfNeeded() {
        guard !didRegisterPhotoObserver else { return }
        didRegisterPhotoObserver = true
        PHPhotoLibrary.shared().register(self)
    }

    private func reloadLibrary() {
        guard authStatus == .authorized || authStatus == .limited else {
            updateEmptyStateUI()
            return
        }
        loadTask?.cancel()
        loadingSpinner.isHidden = false
        loadingSpinner.startAnimating()

        let scope = activeScope
        loadTask = Task { [weak self] in
            let items = await ImportedPhotosRepository.loadItems(scope: scope)
            guard !Task.isCancelled, let self else { return }
            self.loadingSpinner.stopAnimating()
            self.loadingSpinner.isHidden = true
            self.refreshControl.endRefreshing()
            self.allItems = items
            self.itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let validIDs = Set(items.map(\.id))
            self.selectedIDs = self.selectedIDs.intersection(validIDs)
            self.applyFilterAndReload()
        }
    }

    private func applyFilterAndReload() {
        filteredItems = allItems.filter { item in
            switch activeFilter {
            case .all:
                return true
            case .raw:
                return item.format == .raw
            case .rawPlusJpg:
                return item.format == .rawPlusJpg
            case .jpg:
                return item.format == .jpg
            }
        }

        let rawCount = allItems.filter { $0.format == .raw }.count
        let pairCount = allItems.filter { $0.format == .rawPlusJpg }.count
        summaryLabel.text = "共 \(filteredItems.count) 张 · RAW \(rawCount) · RAW+J \(pairCount)"

        sections = groupByDate(filteredItems)

        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        for section in sections {
            snapshot.appendSections([section.key])
            snapshot.appendItems(section.items.map(\.id), toSection: section.key)
        }
        dataSource.apply(snapshot, animatingDifferences: false)

        updateEmptyStateUI()
        refreshSelectionActionBar()
    }

    private func groupByDate(_ items: [ImportedPhotoItem]) -> [DateSection] {
        guard !items.isEmpty else { return [] }
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: Date())

        var orderedKeys: [String] = []
        var grouped: [String: [ImportedPhotoItem]] = [:]
        var titles: [String: String] = [:]

        for item in items {
            let date = item.creationDate
            let key: String
            let title: String
            if date == .distantPast {
                key = "unknown"
                title = "未知日期"
            } else {
                key = Self.dayKeyFormatter.string(from: date)
                if calendar.isDateInToday(date) {
                    title = "今天"
                } else if calendar.isDateInYesterday(date) {
                    title = "昨天"
                } else if calendar.component(.year, from: date) == currentYear {
                    title = Self.sameYearDateFormatter.string(from: date)
                } else {
                    title = Self.otherYearDateFormatter.string(from: date)
                }
            }
            if grouped[key] == nil {
                orderedKeys.append(key)
                titles[key] = title
            }
            grouped[key, default: []].append(item)
        }

        return orderedKeys.compactMap { key in
            guard let groupItems = grouped[key], let title = titles[key] else { return nil }
            return DateSection(key: key, title: title, items: groupItems)
        }
    }

    private func updateEmptyStateUI() {
        let symCfg = UIImage.SymbolConfiguration(pointSize: 40, weight: .medium)

        if authStatus == .notDetermined {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "photo.badge.checkmark", withConfiguration: symCfg)
            emptyTitleLabel.text = "访问手机相册"
            emptySubtitleLabel.text = "允许访问系统相册后，即可像 LUMIX Lab 一样浏览已从相机导入的照片，并自动标记 RAW 与 RAW+JPG 原片。"
            LiquidGlass.configure(emptyPrimaryButton, title: "允许访问相册", systemImage: "checkmark.shield.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
            return
        }

        if authStatus == .denied || authStatus == .restricted {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "lock.rectangle.stack", withConfiguration: symCfg)
            emptyTitleLabel.text = "需要相册读取权限"
            emptySubtitleLabel.text = "请在系统「设置 → LumixFast → 照片」中选择「完全访问」，即可显示已导入的相机原片与 RAW 标记。"
            LiquidGlass.configure(emptyPrimaryButton, title: "前往系统设置", systemImage: "gearshape.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
            return
        }

        guard filteredItems.isEmpty else {
            emptyStateView.isHidden = true
            return
        }

        emptyStateView.isHidden = false
        if !allItems.isEmpty && activeFilter != .all {
            emptyIconView.image = UIImage(systemName: "line.3.horizontal.decrease.circle", withConfiguration: symCfg)
            emptyTitleLabel.text = "当前筛选下没有「\(activeFilter.title)」照片"
            emptySubtitleLabel.text = "当前「\(activeScope.title)」中共有 \(allItems.count) 张照片，点击下方按钮显示全部格式。"
            LiquidGlass.configure(emptyPrimaryButton, title: "显示全部照片", systemImage: "photo.stack", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
        } else {
            emptyIconView.image = UIImage(systemName: "photo.stack", withConfiguration: symCfg)
            emptyTitleLabel.text = "暂无已导入照片"
            emptySubtitleLabel.text = "从「相机」页通过 Wi-Fi 或 USB-C 导入到手机的照片（含 LumixFast 与 LUMIX Lab 相册）都会自动汇总在这里，并在右上角标记 RAW / RAW+JPG。"
            LiquidGlass.configure(emptyPrimaryButton, title: "去相机页导入", systemImage: "camera.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = (activeScope == .systemAllPhotos)
        }
    }

    private func refreshSelectionActionBar() {
        let shouldShow = isSelectionMode && !selectedIDs.isEmpty
        selectionCountLabel.text = "已选 \(selectedIDs.count) 张"

        guard isActionBarShown != shouldShow else { return }
        isActionBarShown = shouldShow
        if shouldShow, selectionActionGlass.isHidden {
            selectionActionGlass.isHidden = false
            selectionActionGlass.alpha = 0
            selectionActionGlass.transform = CGAffineTransform(translationX: 0, y: 20).scaledBy(x: 0.96, y: 0.96)
        }
        view.setNeedsLayout()
        UIView.animate(
            withDuration: 0.34,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.3,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.selectionActionGlass.alpha = shouldShow ? 1 : 0
            self.selectionActionGlass.transform = shouldShow
                ? .identity
                : CGAffineTransform(translationX: 0, y: 20).scaledBy(x: 0.96, y: 0.96)
            self.view.layoutIfNeeded()
        } completion: { _ in
            guard !self.isActionBarShown else { return }
            self.selectionActionGlass.isHidden = true
            self.selectionActionGlass.transform = .identity
        }
    }

    private func thumbnailTargetSize() -> CGSize {
        let width = max(view.bounds.width, 375)
        let columns: CGFloat = width >= 410 ? 4 : 3
        let scale = max(view.window?.screen.scale ?? 3.0, 2.0)
        let side = ((width - 16 - (columns - 1) * 5) / columns) * scale
        return CGSize(width: side, height: side)
    }

    private func reconfigureVisibleCells() {
        var snapshot = dataSource.snapshot()
        let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        snapshot.reconfigureItems(visibleIDs)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func reconfigureItem(_ id: String) {
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(id) != nil {
            snapshot.reconfigureItems([id])
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    // MARK: - Actions

    @objc private func didChangeFilter() {
        if let next = ImportedPhotoFilter(rawValue: filterControl.selectedSegmentIndex) {
            activeFilter = next
            applyFilterAndReload()
        }
    }

    @objc private func didTapToggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedIDs.removeAll()
        }
        updateNavRightButtons()
        reconfigureVisibleCells()
        refreshSelectionActionBar()
    }

    @objc private func didTapRefresh() {
        reloadLibrary()
    }

    @objc private func didPullRefresh() {
        reloadLibrary()
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let pt = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: pt),
              let itemID = dataSource.itemIdentifier(for: indexPath) else { return }
        if !isSelectionMode {
            isSelectionMode = true
            updateNavRightButtons()
        }
        selectedIDs.insert(itemID)
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshSelectionActionBar()
    }

    @objc private func didTapEmptyPrimary() {
        if authStatus == .notDetermined {
            requestAuthorizationAndLoad(promptIfNotDetermined: true)
            return
        }
        if authStatus == .denied || authStatus == .restricted {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
            return
        }
        if !allItems.isEmpty && activeFilter != .all {
            activeFilter = .all
            filterControl.selectedSegmentIndex = 0
            applyFilterAndReload()
            return
        }
        onRequestSwitchToCameraTab?()
    }

    @objc private func didTapEmptySecondary() {
        activeScope = .systemAllPhotos
        title = activeScope.title
        rebuildScopeMenu()
        reloadLibrary()
    }

    @objc private func didTapBatchShare() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        batchShareButton.isEnabled = false

        let assetBoxes = chosen.map { SendablePHAsset($0.asset) }
        Task { [weak self] in
            var images: [UIImage] = []
            for box in assetBoxes {
                if let img = await Self.loadShareImage(for: box) {
                    images.append(img)
                }
            }
            guard let self else { return }
            self.batchShareButton.isEnabled = true
            guard !images.isEmpty else { return }
            let sheet = UIActivityViewController(activityItems: images, applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = self.batchShareButton
            self.present(sheet, animated: true)
        }
    }

    @objc private func didTapBatchDelete() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let assetBoxes = chosen.map { SendablePHAsset($0.asset) }
        let deletedIDs = Set(chosen.map(\.id))

        Task { [weak self] in
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let assets = assetBoxes.map(\.asset)
                    PHAssetChangeRequest.deleteAssets(assets as NSFastEnumeration)
                }
                await ImportHistoryStore.shared.removeAssetIdentifiers(deletedIDs)
                guard let self else { return }
                self.notificationHaptic.notificationOccurred(.success)
                self.selectedIDs.subtract(deletedIDs)
                self.isSelectionMode = false
                self.updateNavRightButtons()
                self.reloadLibrary()
            } catch {
                // Cancelled or failed
            }
        }
    }

    private static func loadShareImage(for box: SendablePHAsset) async -> UIImage? {
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.version = .current
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat

            final class ResumeGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func runOnce(_ block: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    block()
                }
            }
            let guardObj = ResumeGuard()

            PHImageManager.default().requestImageDataAndOrientation(for: box.asset, options: options) { data, _, _, _ in
                guardObj.runOnce {
                    continuation.resume(returning: data.flatMap { UIImage(data: $0) })
                }
            }
        }
    }
}

// MARK: - UICollectionViewDelegate

extension ImportedGalleryViewController: UICollectionViewDelegate {
    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let itemID = dataSource.itemIdentifier(for: indexPath) else { return }

        if isSelectionMode {
            if selectedIDs.contains(itemID) {
                selectedIDs.remove(itemID)
            } else {
                selectedIDs.insert(itemID)
            }
            haptic.selectionChanged()
            reconfigureItem(itemID)
            refreshSelectionActionBar()
            return
        }

        guard let flatIndex = filteredItems.firstIndex(where: { $0.id == itemID }) else { return }
        let previewVC = ImportedPhotoPreviewViewController(
            items: filteredItems,
            initialIndex: flatIndex,
            onLibraryMutated: { [weak self] in
                self?.reloadLibrary()
            }
        )
        let nav = UINavigationController(rootViewController: previewVC)
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true)
    }
}

// MARK: - PHPhotoLibraryChangeObserver

extension ImportedGalleryViewController: PHPhotoLibraryChangeObserver {
    public nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.scheduleExternalLibraryReload()
        }
    }
}

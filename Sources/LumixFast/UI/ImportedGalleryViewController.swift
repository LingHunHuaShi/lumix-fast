import Photos
import UIKit

/// Native iOS Photos-style **相册** tab displaying imported camera photos & videos grouped by shooting date:
/// - Edge-to-edge sharp-corner `1.5pt` grid with pinch-to-zoom (`1 / 2 / 4 / 8` columns) and Square / Aspect-Fit switching.
/// - Unified `全部 / RAW / JPEG / 视频` format filter inside Navigation Bar popup menu.
/// - Video-aware batch sharing and full-screen EXIF / AVPlayer playback preview.
@MainActor
public final class ImportedGalleryViewController: UIViewController {
    /// Invoked when the user taps "去传输页导入" from the empty state.
    public var onRequestSwitchToTransferTab: (() -> Void)?

    // MARK: - State

    private let gridPrefs = GalleryGridPreferences(storageKey: "albums")
    private var gridColumns: GalleryGridColumns
    private var aspectMode: GalleryAspectMode

    private var activeScope: ImportedPhotoScope = .allImported
    private var activeFilter: ImportedPhotoFilter = .all
    private var allItems: [ImportedPhotoItem] = []
    private var filteredItems: [ImportedPhotoItem] = []
    private var sections: [GalleryDateSection<ImportedPhotoItem>] = []
    private var itemsByID: [String: ImportedPhotoItem] = [:]
    private var selectedIDs: Set<String> = []
    private var isSelectionMode = false {
        didSet {
            dragSelectHandler?.isEnabled = isSelectionMode && !isPinchZooming
        }
    }
    private var isPinchZooming = false
    private var isActionBarShown = false
    private var lastBatchMenuHadSelection = false
    private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    private let imageManager = PHCachingImageManager()
    private var pinchZoomHandler: GalleryPinchZoomHandler?
    private var dragSelectHandler: GalleryDragSelectHandler?
    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    nonisolated(unsafe) private var debouncedReloadTask: Task<Void, Never>?
    private var needsReloadOnAppear = false
    nonisolated(unsafe) private var didRegisterPhotoObserver = false
    nonisolated(unsafe) private var importObserver: (any NSObjectProtocol)?

    private let haptic = UISelectionFeedbackGenerator()
    private let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - Native UI Hierarchy

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private let refreshControl = UIRefreshControl()

    private let emptyStateView: UIView = {
        let v = UIView()
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let emptyIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 42, weight: .regular)
        let iv = UIImageView(image: UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: cfg))
        iv.tintColor = .secondaryLabel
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
        l.font = .systemFont(ofSize: 14, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.numberOfLines = 0
        return l
    }()

    private let emptyPrimaryButton: UIButton = {
        let b = LiquidGlass.makeButton(title: L10n.tr("albums.empty.no_photos.primary_button"), systemImage: "arrow.down.circle.fill", role: .prominent, tint: .systemBlue)
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    private let emptySecondaryButton: UIButton = {
        let b = LiquidGlass.makeButton(title: L10n.tr("albums.empty.no_photos.secondary_button"), systemImage: "photo.on.rectangle.angled", role: .standard, tint: .label, compact: true)
        b.isHidden = true
        return b
    }()

    // Floating single-row Liquid Glass batch selection capsule
    private let selectionActionGlass = GlassView(style: .regular, shape: .capsule, interactive: false)

    private let selectionCountLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let batchShareButton: UIButton = {
        let b = LiquidGlass.makeButton(title: L10n.tr("common.share"), systemImage: "square.and.arrow.up", role: .prominent, tint: .systemBlue, compact: true)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }()

    private let batchDeleteButton: UIButton = {
        let b = LiquidGlass.makeButton(title: L10n.tr("common.delete"), systemImage: "trash", role: .standard, tint: .systemRed, compact: true)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }()

    // MARK: - Init & Lifecycle

    public init() {
        self.gridColumns = gridPrefs.columns
        self.aspectMode = gridPrefs.aspectMode
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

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
        navigationItem.largeTitleDisplayMode = .always
        view.backgroundColor = .systemBackground

        updateNavigationTitle()
        setupCollectionView()
        setupLayout()
        setupBindings()
        rebuildNavigationMenus()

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

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        imageManager.stopCachingImagesForAllAssets()
    }

    private func resetImageCaching() {
        imageManager.stopCachingImagesForAllAssets()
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
        let bottomInset: CGFloat = isActionBarShown ? max(78, selectionActionGlass.bounds.height + 22) : 16
        if abs(collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    // MARK: - Grid Zoom & Layout Switching

    private func setGridColumns(_ next: GalleryGridColumns, anchorIndexPath: IndexPath? = nil) {
        pinchZoomHandler?.cancelActiveTransitionIfNeeded()
        guard gridColumns != next else { return }
        let zoomingLarger = next.rawValue < gridColumns.rawValue
        let badgeVisibilityChanged = (gridColumns.showsCornerBadges != next.showsCornerBadges)
            || (gridColumns.showsCompactSelection != next.showsCompactSelection)
        gridColumns = next
        gridPrefs.columns = next
        resetImageCaching()

        GalleryGridLayoutFactory.applyTransition(
            to: collectionView,
            columns: next,
            anchorIndexPath: anchorIndexPath,
            includeDateHeaders: true
        )
        if zoomingLarger || badgeVisibilityChanged {
            reconfigureVisibleCells()
        }
        rebuildNavigationMenus()
    }

    private func setAspectMode(_ mode: GalleryAspectMode) {
        guard aspectMode != mode else { return }
        aspectMode = mode
        gridPrefs.aspectMode = mode
        resetImageCaching()
        reconfigureVisibleCells()
        rebuildNavigationMenus()
    }

    // MARK: - Setup & Native Navigation Menus

    private func updateNavigationTitle() {
        switch activeScope {
        case .allImported:
            title = L10n.tr("tab.albums")
        default:
            title = activeScope.title
        }
    }

    private func rebuildNavigationMenus() {
        lastBatchMenuHadSelection = !selectedIDs.isEmpty
        if isSelectionMode {
            let selectAll = UIAction(
                title: L10n.tr("gallery.batch.select_current"),
                image: UIImage(systemName: "checkmark.circle")
            ) { [weak self] _ in
                self?.selectAllItems()
            }
            let clearSel = UIAction(
                title: L10n.tr("gallery.batch.clear"),
                image: UIImage(systemName: "xmark.circle"),
                attributes: selectedIDs.isEmpty ? [.disabled] : []
            ) { [weak self] _ in
                self?.clearSelection()
            }
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: L10n.tr("gallery.batch.button"),
                menu: UIMenu(title: L10n.tr("gallery.batch.menu_title"), children: [selectAll, clearSel])
            )
        } else {
            let scopeActions = ImportedPhotoScope.allCases.map { scope in
                UIAction(
                    title: scope.title,
                    subtitle: scope.subtitle,
                    image: UIImage(systemName: scope.systemImage),
                    state: (scope == activeScope) ? .on : .off
                ) { [weak self] _ in
                    guard let self, self.activeScope != scope else { return }
                    self.activeScope = scope
                    self.updateNavigationTitle()
                    self.selectedIDs.removeAll()
                    self.isSelectionMode = false
                    self.rebuildNavigationMenus()
                    self.refreshSelectionActionBar()
                    self.reloadLibrary()
                }
            }
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                image: UIImage(systemName: "square.stack"),
                menu: UIMenu(title: L10n.tr("scope.menu_title"), children: scopeActions)
            )
        }

        let selectBtn = UIBarButtonItem(
            title: isSelectionMode ? L10n.tr("common.done") : L10n.tr("common.select"),
            style: isSelectionMode ? .done : .plain,
            target: self,
            action: #selector(didTapToggleSelectionMode)
        )

        // 1. Unified Media Format filter (全部 / RAW / JPEG / 视频)
        let filterActions = ImportedPhotoFilter.allCases.map { filter in
            UIAction(
                title: filter.title,
                image: UIImage(systemName: filter.systemImage),
                state: (filter == activeFilter) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeFilter != filter else { return }
                self.activeFilter = filter
                self.applyFilterAndReload()
                self.rebuildNavigationMenus()
            }
        }
        let filterSection = UIMenu(title: L10n.tr("filter.media_menu_title"), options: .displayInline, children: filterActions)

        // 2. View & Layout submenu (Square vs Aspect-Fit + 1 / 2 / 4 / 8 columns)
        let aspectActions = GalleryAspectMode.allCases.map { mode in
            UIAction(
                title: mode.title,
                image: UIImage(systemName: mode.systemImage),
                state: (mode == aspectMode) ? .on : .off
            ) { [weak self] _ in
                self?.setAspectMode(mode)
            }
        }
        let columnActions = GalleryGridColumns.allCases.map { cols in
            UIAction(
                title: cols.title,
                state: (cols == gridColumns) ? .on : .off
            ) { [weak self] _ in
                self?.setGridColumns(cols)
            }
        }
        let layoutSubmenu = UIMenu(
            title: L10n.tr("grid.layout.menu_title", gridColumns.shortLabel),
            image: UIImage(systemName: "square.grid.2x2"),
            children: [
                UIMenu(title: L10n.tr("grid.layout.aspect_section"), options: .displayInline, children: aspectActions),
                UIMenu(title: L10n.tr("grid.layout.columns_section"), options: .displayInline, children: columnActions)
            ]
        )
        let layoutSection = UIMenu(title: "", options: .displayInline, children: [layoutSubmenu])

        // 3. Refresh action
        let refreshSection = UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: L10n.tr("albums.action.refresh"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.reloadLibrary()
            }
        ])

        let isFiltered = (activeFilter != .all)
        let filterIcon = isFiltered
            ? "line.3.horizontal.decrease.circle.fill"
            : "line.3.horizontal.decrease.circle"
        let filterBtn = UIBarButtonItem(
            image: UIImage(systemName: filterIcon),
            menu: UIMenu(children: [filterSection, layoutSection, refreshSection])
        )
        filterBtn.tintColor = isFiltered ? .systemBlue : nil

        navigationItem.rightBarButtonItems = [selectBtn, filterBtn]
    }

    private func setupCollectionView() {
        let layout = GalleryGridLayoutFactory.makeLayout(columns: gridColumns, includeDateHeaders: true)

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(ImportedPhotoCell.self, forCellWithReuseIdentifier: ImportedPhotoCell.reuseIdentifier)
        collectionView.register(
            GalleryDateHeaderView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: GalleryDateHeaderView.reuseIdentifier
        )
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.alwaysBounceVertical = true
        collectionView.refreshControl = refreshControl
        refreshControl.addTarget(self, action: #selector(didPullRefresh), for: .valueChanged)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        collectionView.addGestureRecognizer(longPress)

        pinchZoomHandler = GalleryPinchZoomHandler(
            collectionView: collectionView,
            includeDateHeaders: true,
            currentColumns: { [weak self] in self?.gridColumns ?? .defaultColumns },
            onApplyColumnsImmediate: { [weak self] next in
                guard let self else { return }
                self.gridColumns = next
                self.gridPrefs.columns = next
            },
            onPinchStateChanged: { [weak self] active in
                guard let self else { return }
                self.isPinchZooming = active
                self.dragSelectHandler?.isEnabled = self.isSelectionMode && !active
            },
            onInteractionEnded: { [weak self] finalCols in
                guard let self else { return }
                self.gridColumns = finalCols
                self.gridPrefs.columns = finalCols
                self.resetImageCaching()
                self.reconfigureVisibleCells()
                self.refreshVisibleDateHeaders()
                self.rebuildNavigationMenus()
            }
        )

        dragSelectHandler = GalleryDragSelectHandler(
            collectionView: collectionView,
            orderedItemIDs: { [weak self] in
                self?.dataSource.snapshot().itemIdentifiers ?? []
            },
            itemIDAtIndexPath: { [weak self] indexPath in
                self?.dataSource.itemIdentifier(for: indexPath)
            },
            currentSelectedIDs: { [weak self] in
                self?.selectedIDs ?? []
            },
            onApplySelection: { [weak self] newSelection, changedIDs in
                guard let self else { return }
                self.selectedIDs = newSelection
                var snapshot = self.dataSource.snapshot()
                let visibleChanged = self.collectionView.indexPathsForVisibleItems.compactMap { ip -> String? in
                    guard let id = self.dataSource.itemIdentifier(for: ip),
                          changedIDs.contains(id),
                          snapshot.indexOfItem(id) != nil else { return nil }
                    return id
                }
                if !visibleChanged.isEmpty {
                    snapshot.reconfigureItems(visibleChanged)
                    self.dataSource.apply(snapshot, animatingDifferences: false)
                }
                self.refreshVisibleDateHeaders()
                self.refreshSelectionActionBar()
            }
        )
        dragSelectHandler?.isEnabled = isSelectionMode && !isPinchZooming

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
                isItemSelected: self.selectedIDs.contains(item.id),
                aspectMode: self.aspectMode,
                showsCornerBadges: self.gridColumns.showsCornerBadges && !self.isPinchZooming,
                compactSelection: self.gridColumns.showsCompactSelection,
                fastDeliveryOnly: self.isPinchZooming
            )
            return cell
        }

        dataSource.supplementaryViewProvider = { [weak self] cv, kind, indexPath in
            guard kind == UICollectionView.elementKindSectionHeader,
                  let header = cv.dequeueReusableSupplementaryView(
                      ofKind: kind,
                      withReuseIdentifier: GalleryDateHeaderView.reuseIdentifier,
                      for: indexPath
                  ) as? GalleryDateHeaderView,
                  let self,
                  indexPath.section < self.sections.count else {
                return UICollectionReusableView()
            }
            self.configureDateHeader(header, at: indexPath.section)
            return header
        }
    }

    private func configureDateHeader(_ header: GalleryDateHeaderView, at sectionIndex: Int) {
        let section = sections[sectionIndex]
        let titleSuffix = (sectionIndex == 0 && activeFilter != .all) ? " · \(activeFilter.title)" : ""
        if isSelectionMode {
            let sectionIDs = section.items.map(\.id)
            let allSelected = !sectionIDs.isEmpty && sectionIDs.allSatisfy { selectedIDs.contains($0) }
            let sectionKey = section.key
            header.configure(
                title: section.title + titleSuffix,
                count: section.items.count,
                selectionActionTitle: allSelected ? L10n.tr("grid.section.deselect_day") : L10n.tr("grid.section.select_day"),
                onSelectionAction: { [weak self] in
                    self?.toggleSelectionForDateSection(key: sectionKey)
                }
            )
        } else {
            header.configure(title: section.title + titleSuffix, count: section.items.count)
        }
    }

    private func setupLayout() {
        view.addSubview(collectionView)
        view.addSubview(emptyStateView)
        view.addSubview(selectionActionGlass)

        let emptyStack = UIStackView(arrangedSubviews: [
            emptyIconView,
            emptyTitleLabel,
            emptySubtitleLabel,
            emptyPrimaryButton,
            emptySecondaryButton
        ])
        emptyStack.axis = .vertical
        emptyStack.alignment = .center
        emptyStack.spacing = 10
        emptyStack.setCustomSpacing(20, after: emptySubtitleLabel)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyStack)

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
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            emptyStateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -16),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor),
            emptyPrimaryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 196),

            selectionActionGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            selectionActionGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            selectionActionGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            selectionActionGlass.heightAnchor.constraint(equalToConstant: 54),

            actionRow.leadingAnchor.constraint(equalTo: selectionActionGlass.contentView.leadingAnchor, constant: 18),
            actionRow.trailingAnchor.constraint(equalTo: selectionActionGlass.contentView.trailingAnchor, constant: -10),
            actionRow.centerYAnchor.constraint(equalTo: selectionActionGlass.contentView.centerYAnchor)
        ])
    }

    private func setupBindings() {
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

        let scope = activeScope
        loadTask = Task { [weak self] in
            let items = await ImportedPhotosRepository.loadItems(scope: scope)
            guard !Task.isCancelled, let self else { return }
            self.refreshControl.endRefreshing()
            self.resetImageCaching()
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
                return item.format.hasRAW
            case .jpeg:
                return item.format.hasJPG
            case .video:
                return item.format == .video
            }
        }

        sections = GalleryDateGrouping.group(filteredItems, dateOf: \.creationDate)

        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        for section in sections {
            snapshot.appendSections([section.key])
            snapshot.appendItems(section.items.map(\.id), toSection: section.key)
        }
        dataSource.apply(snapshot, animatingDifferences: false)

        updateEmptyStateUI()
        refreshVisibleDateHeaders()
        refreshSelectionActionBar()
    }

    private func updateEmptyStateUI() {
        let symCfg = UIImage.SymbolConfiguration(pointSize: 42, weight: .regular)

        if authStatus == .notDetermined {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "photo.badge.checkmark", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.auth_prompt.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.auth_prompt_media.subtitle")
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.auth_prompt.button"), systemImage: "checkmark.shield.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
            return
        }

        if authStatus == .denied || authStatus == .restricted {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "lock.rectangle.stack", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.auth_denied.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.auth_denied_short.subtitle")
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.auth_denied.button"), systemImage: "gearshape.fill", role: .prominent, tint: .systemBlue)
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
            emptyTitleLabel.text = L10n.tr("albums.empty.filtered_media.title", activeFilter.title)
            emptySubtitleLabel.text = L10n.tr("albums.empty.filtered_media.subtitle", activeScope.title, allItems.count)
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("common.show_all"), systemImage: "photo.stack", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
        } else {
            emptyIconView.image = UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.no_media.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.no_media.subtitle")
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.no_photos.primary_button"), systemImage: "arrow.down.circle.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = (activeScope == .systemAllPhotos)
        }
    }

    private func refreshSelectionActionBar() {
        if isSelectionMode {
            let hasSelection = !selectedIDs.isEmpty
            if hasSelection != lastBatchMenuHadSelection {
                rebuildNavigationMenus()
            }
        }

        let shouldShow = isSelectionMode && !selectedIDs.isEmpty
        selectionCountLabel.text = L10n.tr("albums.selection.items_count", selectedIDs.count)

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
        let columns = CGFloat(gridColumns.rawValue)
        let scale = max(traitCollection.displayScale, 2.0)
        let rawSide = (width / columns) * scale
        let clamped = min(1280, max(120, rawSide))
        return CGSize(width: clamped, height: clamped)
    }

    private func reconfigureVisibleCells() {
        var snapshot = dataSource.snapshot()
        let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !visibleIDs.isEmpty else { return }
        snapshot.reconfigureItems(visibleIDs)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func refreshVisibleDateHeaders() {
        let visibleHeaderIPs = collectionView.indexPathsForVisibleSupplementaryElements(
            ofKind: UICollectionView.elementKindSectionHeader
        )
        for ip in visibleHeaderIPs where ip.section < sections.count {
            if let header = collectionView.supplementaryView(
                forElementKind: UICollectionView.elementKindSectionHeader,
                at: ip
            ) as? GalleryDateHeaderView {
                configureDateHeader(header, at: ip.section)
            }
        }
    }

    private func reconfigureItem(_ id: String) {
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(id) != nil {
            snapshot.reconfigureItems([id])
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    // MARK: - Actions

    @objc private func didTapToggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedIDs.removeAll()
        }
        rebuildNavigationMenus()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshSelectionActionBar()
    }

    private func selectAllItems() {
        guard !filteredItems.isEmpty else { return }
        isSelectionMode = true
        selectedIDs = Set(filteredItems.map(\.id))
        haptic.selectionChanged()
        rebuildNavigationMenus()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshSelectionActionBar()
    }

    private func clearSelection() {
        selectedIDs.removeAll()
        rebuildNavigationMenus()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshSelectionActionBar()
    }

    private func toggleSelectionForDateSection(key: String) {
        guard let section = sections.first(where: { $0.key == key }) else { return }
        let ids = section.items.map(\.id)
        let allSelected = !ids.isEmpty && ids.allSatisfy { selectedIDs.contains($0) }
        if allSelected {
            selectedIDs.subtract(ids)
        } else {
            selectedIDs.formUnion(ids)
        }
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshSelectionActionBar()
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
            rebuildNavigationMenus()
        }
        selectedIDs.insert(itemID)
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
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
            applyFilterAndReload()
            rebuildNavigationMenus()
            return
        }
        onRequestSwitchToTransferTab?()
    }

    @objc private func didTapEmptySecondary() {
        activeScope = .systemAllPhotos
        updateNavigationTitle()
        rebuildNavigationMenus()
        reloadLibrary()
    }

    @objc private func didTapBatchShare() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        batchShareButton.isEnabled = false

        let pairs = chosen.map { (format: $0.format, box: SendablePHAsset($0.asset)) }
        let stageDir = ImportedPhotosRepository.makeShareStagingDirectory()
        Task { [weak self] in
            defer { self?.batchShareButton.isEnabled = true }
            var activityItems: [Any] = []
            for entry in pairs {
                if entry.format == .video {
                    if let url = await ImportedPhotosRepository.loadShareVideoURL(for: entry.box) {
                        activityItems.append(url)
                    }
                } else if let fileURL = await ImportedPhotosRepository.loadSharePhotoFileURL(for: entry.box, inDirectory: stageDir) {
                    activityItems.append(fileURL)
                } else if let img = await ImportedPhotosRepository.loadShareImage(for: entry.box) {
                    activityItems.append(img)
                }
            }
            guard let self, !activityItems.isEmpty else {
                if let stageDir {
                    try? FileManager.default.removeItem(at: stageDir)
                }
                return
            }
            let sheet = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = self.batchShareButton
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

    @objc private func didTapBatchDelete() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let assetBoxes = chosen.map { SendablePHAsset($0.asset) }
        let deletedIDs = Set(chosen.map(\.id))
        batchDeleteButton.isEnabled = false

        Task { [weak self] in
            defer { self?.batchDeleteButton.isEnabled = true }
            do {
                try await ImportedPhotosRepository.deleteAssets(assetBoxes)
                await ImportHistoryStore.shared.removeAssetIdentifiers(deletedIDs)
                guard let self else { return }
                self.notificationHaptic.notificationOccurred(.success)
                self.selectedIDs.subtract(deletedIDs)
                self.isSelectionMode = false
                self.rebuildNavigationMenus()
                self.refreshSelectionActionBar()
                self.reloadLibrary()
            } catch {
                if (error as? PHPhotosError)?.code != .userCancelled {
                    DebugLogger.shared.warn("Library", "批量删除照片失败: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - UICollectionViewDelegate & Prefetching

extension ImportedGalleryViewController: UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    private func makeCachingRequestOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return options
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !isPinchZooming else { return }
        let assets = indexPaths.prefix(16).compactMap { ip -> PHAsset? in
            guard let id = dataSource.itemIdentifier(for: ip) else { return nil }
            return itemsByID[id]?.asset
        }
        guard !assets.isEmpty else { return }
        let contentMode: PHImageContentMode = (aspectMode == .square) ? .aspectFill : .aspectFit
        imageManager.startCachingImages(
            for: assets,
            targetSize: thumbnailTargetSize(),
            contentMode: contentMode,
            options: makeCachingRequestOptions()
        )
    }

    public func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        let assets = indexPaths.compactMap { ip -> PHAsset? in
            guard let id = dataSource.itemIdentifier(for: ip) else { return nil }
            return itemsByID[id]?.asset
        }
        guard !assets.isEmpty else { return }
        let contentMode: PHImageContentMode = (aspectMode == .square) ? .aspectFill : .aspectFit
        imageManager.stopCachingImages(
            for: assets,
            targetSize: thumbnailTargetSize(),
            contentMode: contentMode,
            options: makeCachingRequestOptions()
        )
    }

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
            refreshVisibleDateHeaders()
            refreshSelectionActionBar()
            return
        }

        guard let index = filteredItems.firstIndex(where: { $0.id == itemID }) else { return }
        let previewVC = ImportedPhotoPreviewViewController(
            items: filteredItems,
            initialIndex: index,
            onLibraryMutated: { [weak self] in
                self?.reloadLibrary()
            }
        )
        let nav = UINavigationController(rootViewController: previewVC)
        nav.modalPresentationStyle = .overFullScreen
        nav.modalPresentationCapturesStatusBarAppearance = true
        present(nav, animated: true)
    }
}

// MARK: - PHPhotoLibraryChangeObserver

extension ImportedGalleryViewController: PHPhotoLibraryChangeObserver {
    nonisolated public func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.scheduleExternalLibraryReload()
        }
    }
}

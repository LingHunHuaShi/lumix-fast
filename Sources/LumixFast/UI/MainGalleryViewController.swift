import UIKit
import UniformTypeIdentifiers

/// Connected camera photo/video transfer gallery adhering strictly to iOS 26 HIG:
/// - Edge-to-edge full-bleed sharp-corner grid (`1.5pt` gap) grouped by shooting date (`今天` / `昨天` / `M月d日`).
/// - Pinch-to-zoom across `4 / 8` columns + Square / Aspect-Fit grid switching.
/// - Unified `全部 / RAW / JPEG / 视频` format filter + independent `仅显示未导入` toggle in native Nav Bar popup menu.
/// - Native iOS 26 `navigationItem.subtitle` + single-row floating Liquid Glass transfer capsule.
@MainActor
public final class MainGalleryViewController: UIViewController {
    // MARK: - Placeholder Identifiers

    private static let placeholderSectionKey = "__loading_placeholders__"
    private static let placeholderIDPrefix = "__ph_"
    private static func isPlaceholderID(_ id: String) -> Bool {
        id.hasPrefix(placeholderIDPrefix)
    }

    // MARK: - Dependencies

    private let hub: CameraSessionHub
    private let source: any CameraPhotoSource
    private let onDisconnected: (() -> Void)?

    // MARK: - State

    private let gridPrefs = GalleryGridPreferences(storageKey: "transfer", allowedColumns: GalleryGridColumns.transferColumns)
    private var gridColumns: GalleryGridColumns
    private var aspectMode: GalleryAspectMode

    private var allItems: [CameraPhotoItem] = []
    private var filteredItems: [CameraPhotoItem] = []
    private var dateSections: [GalleryDateSection<CameraPhotoItem>] = []
    private var itemsByID: [String: CameraPhotoItem] = [:]
    private var importedKeys: Set<String> = []
    private var selectedIDs: Set<String> = []
    private var lastRenderedPlaceholderRange: Range<Int> = 0..<0

    private var activeFilter: PhotoFilter = .all
    private var onlyUnimported = false
    private var importPreference: ImportFormatPreference = ImportFormatPreference.loadSaved()
    private var isSelectionMode = false {
        didSet {
            dragSelectHandler?.isEnabled = isSelectionMode && !isPinchZooming
        }
    }
    private var isPinchZooming = false
    private var isTransferring = false
    private var isTransferBarShown = false
    private var lastBatchMenuHadSelection = false
    private var latestState: CameraConnectionState = .disconnected(reason: nil)
    private var latestDeviceStatus: CameraDeviceStatus?
    private var catalogLoading: CatalogLoadingProgress = .idle

    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var scrollDemandToken: UUID?
    private var pinchZoomHandler: GalleryPinchZoomHandler?
    private var dragSelectHandler: GalleryDragSelectHandler?
    private nonisolated(unsafe) var historyResetObserver: (any NSObjectProtocol)?

    private let haptic = UISelectionFeedbackGenerator()
    private let notificationHaptic = UINotificationFeedbackGenerator()
    private let navSubtitleFallback = NavigationSubtitleFallbackView()

    // MARK: - Content Hierarchy

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private let refreshControl = UIRefreshControl()

    private let catalogProgressView: UIProgressView = {
        let pv = UIProgressView(progressViewStyle: .bar)
        pv.translatesAutoresizingMaskIntoConstraints = false
        pv.trackTintColor = .clear
        pv.progressTintColor = .systemBlue
        pv.isUserInteractionEnabled = false
        pv.isHidden = true
        return pv
    }()

    private let emptyStateView: UIView = {
        let v = UIView()
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let emptySpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .large)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        return ai
    }()

    private let emptyIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 42, weight: .regular)
        let iv = UIImageView(image: UIImage(systemName: "photo.on.rectangle", withConfiguration: cfg))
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

    private let emptyActionButton: UIButton = {
        let b = LiquidGlass.makeButton(title: L10n.tr("gallery.empty.no_photos.button"), systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    private let transferBar = TransferBarView()

    // MARK: - Init & Lifecycle

    public init(
        hub: CameraSessionHub,
        source: any CameraPhotoSource,
        onDisconnected: (() -> Void)? = nil
    ) {
        self.hub = hub
        self.source = source
        self.onDisconnected = onDisconnected
        self.gridColumns = gridPrefs.columns
        self.aspectMode = gridPrefs.aspectMode
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let historyResetObserver {
            NotificationCenter.default.removeObserver(historyResetObserver)
        }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.hidesBackButton = true

        setupCollectionView()
        setupLayout()
        setupBindings()
        wireSource()
        rebuildNavigationBarItems()

        historyResetObserver = NotificationCenter.default.addObserver(
            forName: CameraSessionHub.importHistoryDidResetNotification,
            object: hub,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.importedKeys = await ImportHistoryStore.shared.allImportedKeys()
                self.applyFilterAndReload()
            }
        }

        Task { [weak self] in
            guard let self else { return }
            self.importedKeys = await ImportHistoryStore.shared.allImportedKeys()
            let state = await self.source.currentState
            self.handleConnectionState(state)
            await self.loadInitialCatalog()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bottomInset: CGFloat = isTransferBarShown ? max(78, transferBar.bounds.height + 22) : 16
        if abs(collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        ImageThumbnailCache.shared.evictPreviewMemoryCache()
    }

    // MARK: - Setup

    private func setupCollectionView() {
        let layout = GalleryGridLayoutFactory.makeLayout(columns: gridColumns, includeDateHeaders: true)

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuseIdentifier)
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
            allowedColumns: GalleryGridColumns.transferColumns,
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
                if active {
                    self.beginScrollDemand()
                } else {
                    self.endScrollDemand()
                }
            },
            onInteractionEnded: { [weak self] finalCols in
                guard let self else { return }
                self.gridColumns = finalCols
                self.gridPrefs.columns = finalCols
                self.reconfigureVisibleCells()
                self.refreshVisibleDateHeaders()
                self.rebuildNavigationBarItems()
            }
        )

        dragSelectHandler = GalleryDragSelectHandler(
            collectionView: collectionView,
            orderedItemIDs: { [weak self] in
                (self?.dataSource.snapshot().itemIdentifiers ?? []).filter { !Self.isPlaceholderID($0) }
            },
            itemIDAtIndexPath: { [weak self] indexPath in
                guard let id = self?.dataSource.itemIdentifier(for: indexPath),
                      !Self.isPlaceholderID(id) else { return nil }
                return id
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
                self.refreshTransferBar()
            }
        )
        dragSelectHandler?.isEnabled = isSelectionMode && !isPinchZooming

        dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { [weak self] cv, indexPath, itemID in
            guard let cell = cv.dequeueReusableCell(
                withReuseIdentifier: PhotoGridCell.reuseIdentifier,
                for: indexPath
            ) as? PhotoGridCell,
                  let self else {
                return UICollectionViewCell()
            }
            if Self.isPlaceholderID(itemID) {
                cell.configureAsPlaceholder(aspectMode: self.aspectMode)
                return cell
            }
            guard let item = self.itemsByID[itemID] else {
                return UICollectionViewCell()
            }
            let imported = self.importedKeys.contains(item.dedupKey)
            let selected = self.selectedIDs.contains(item.id)
            cell.configure(
                with: item,
                isImported: imported,
                isSelectionMode: self.isSelectionMode,
                isItemSelected: selected,
                aspectMode: self.aspectMode,
                showsCornerBadges: self.gridColumns.showsCornerBadges && !self.isPinchZooming,
                compactSelection: self.gridColumns.showsCompactSelection,
                preferPreviewImage: false,
                deferRemoteFetch: self.isPinchZooming,
                source: self.source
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
                  let self else {
                return UICollectionReusableView()
            }
            let sectionID = self.dataSource.sectionIdentifier(for: indexPath.section)
            if sectionID == Self.placeholderSectionKey {
                let title = self.dateSections.isEmpty
                    ? (self.catalogLoading.message ?? L10n.tr("gallery.placeholder.syncing_latest"))
                    : L10n.tr("gallery.placeholder.loading_more")
                header.configure(title: title, count: self.lastRenderedPlaceholderRange.count)
                return header
            }
            guard indexPath.section < self.dateSections.count else {
                return UICollectionReusableView()
            }
            self.configureDateHeader(header, for: self.dateSections[indexPath.section])
            return header
        }
    }

    private func configureDateHeader(_ header: GalleryDateHeaderView, for section: GalleryDateSection<CameraPhotoItem>) {
        if isSelectionMode {
            let sectionIDs = section.items.map(\.id)
            let allSelected = !sectionIDs.isEmpty && sectionIDs.allSatisfy { selectedIDs.contains($0) }
            let sectionKey = section.key
            header.configure(
                title: section.title,
                count: section.items.count,
                selectionActionTitle: allSelected ? L10n.tr("grid.section.deselect_day") : L10n.tr("grid.section.select_day"),
                onSelectionAction: { [weak self] in
                    self?.toggleSelectionForDateSection(key: sectionKey)
                }
            )
        } else {
            header.configure(title: section.title, count: section.items.count)
        }
    }

    private func setupLayout() {
        view.addSubview(collectionView)
        view.addSubview(catalogProgressView)
        view.addSubview(emptyStateView)
        view.addSubview(transferBar)

        let emptyStack = UIStackView(arrangedSubviews: [
            emptySpinner,
            emptyIconView,
            emptyTitleLabel,
            emptySubtitleLabel,
            emptyActionButton
        ])
        emptyStack.axis = .vertical
        emptyStack.alignment = .center
        emptyStack.spacing = 10
        emptyStack.setCustomSpacing(18, after: emptySubtitleLabel)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyStack)

        transferBar.isHidden = true

        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            catalogProgressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            catalogProgressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            catalogProgressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            catalogProgressView.heightAnchor.constraint(equalToConstant: 2),

            emptyStateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -16),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor),
            emptyActionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),

            transferBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            transferBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            transferBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10)
        ])
    }

    private func setupBindings() {
        emptyActionButton.addTarget(self, action: #selector(didTapEmptyAction), for: .touchUpInside)

        transferBar.onImportTapped = { [weak self] in
            self?.startBatchImport()
        }
        transferBar.onCancelTapped = { [weak self] in
            Task { [weak self] in
                await self?.hub.transferCoordinator.cancelCurrentBatch()
            }
        }
        transferBar.onFormatPreferenceChanged = { [weak self] pref in
            self?.importPreference = pref
            pref.save()
            self?.refreshTransferBar()
        }
    }

    private func wireSource() {
        source.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleConnectionState(state)
            }
        }
        source.onItemsUpdated = { [weak self] items in
            Task { @MainActor [weak self] in
                self?.updateItems(items)
            }
        }
        source.onLoadingProgress = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.updateCatalogLoading(progress)
            }
        }
    }

    private func loadInitialCatalog() async {
        if let lab = source as? LumixLabWiFiSource, !lab.cachedCatalogItems.isEmpty {
            updateItems(lab.cachedCatalogItems)
            return
        }
        if let legacy = source as? WiFiCameraSource, !legacy.cachedCatalogItems.isEmpty {
            updateItems(legacy.cachedCatalogItems)
            return
        }
        if let vol = source as? ExternalVolumePhotoSource, !vol.cachedCatalogItems.isEmpty {
            updateItems(vol.cachedCatalogItems)
            return
        }

        updateCatalogLoading(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: L10n.tr("gallery.loading_media"))
        )
        do {
            let items = try await source.refreshPhotoList()
            updateItems(items)
        } catch {
            updateCatalogLoading(.idle)
            DebugLogger.shared.error("Gallery", "加载相机照片列表失败: \(error.localizedDescription)")
            showGlassToast(L10n.tr("gallery.load_failed", error.localizedDescription))
            updateEmptyState()
        }
    }

    // MARK: - Grid Zoom & Layout Switching

    private func setGridColumns(_ next: GalleryGridColumns, anchorIndexPath: IndexPath? = nil) {
        pinchZoomHandler?.cancelActiveTransitionIfNeeded()
        guard gridColumns != next else { return }
        let badgeVisibilityChanged = (gridColumns.showsCornerBadges != next.showsCornerBadges)
            || (gridColumns.showsCompactSelection != next.showsCompactSelection)
        gridColumns = next
        gridPrefs.columns = next

        GalleryGridLayoutFactory.applyTransition(
            to: collectionView,
            columns: next,
            anchorIndexPath: anchorIndexPath,
            includeDateHeaders: true
        )
        if badgeVisibilityChanged {
            reconfigureVisibleCells()
        }
        rebuildNavigationBarItems()
    }

    private func setAspectMode(_ mode: GalleryAspectMode) {
        guard aspectMode != mode else { return }
        aspectMode = mode
        gridPrefs.aspectMode = mode
        reconfigureVisibleCells()
        rebuildNavigationBarItems()
    }

    // MARK: - Native iOS Navigation Bar & Popup Menus

    private func rebuildNavigationBarItems() {
        lastBatchMenuHadSelection = !selectedIDs.isEmpty
        if isSelectionMode {
            let selectUnimported = UIAction(
                title: L10n.tr("gallery.batch.select_unimported_short"),
                image: UIImage(systemName: "sparkles")
            ) { [weak self] _ in
                self?.selectUnimportedItems()
            }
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
                menu: UIMenu(title: L10n.tr("gallery.batch.menu_title"), children: [selectUnimported, selectAll, clearSel])
            )
        } else if source.linkType == .usbStorage {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: L10n.tr("common.back"),
                style: .plain,
                target: self,
                action: #selector(didTapDisconnectOrClose)
            )
        } else {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: L10n.tr("common.disconnect"),
                style: .plain,
                target: self,
                action: #selector(didTapDisconnectOrClose)
            )
        }

        let selectBtn = UIBarButtonItem(
            title: isSelectionMode ? L10n.tr("common.done") : L10n.tr("common.select"),
            style: isSelectionMode ? .done : .plain,
            target: self,
            action: #selector(didTapToggleSelectionMode)
        )

        var menuSections: [UIMenuElement] = []

        // 1. Unified Media Format filter (全部 / RAW / JPEG / 视频)
        let filterActions = PhotoFilter.allCases.map { filter in
            UIAction(
                title: filter.title,
                image: UIImage(systemName: filter.systemImage),
                state: (filter == activeFilter) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeFilter != filter else { return }
                self.activeFilter = filter
                self.applyFilterAndReload()
                self.rebuildNavigationBarItems()
            }
        }
        menuSections.append(UIMenu(title: L10n.tr("filter.media_menu_title"), options: .displayInline, children: filterActions))

        // 2. Independent "Unimported only" toggle (combinable with RAW / JPEG / 视频)
        let unimportedToggle = UIAction(
            title: L10n.tr("filter.only_unimported"),
            image: UIImage(systemName: "tray.and.arrow.down"),
            state: onlyUnimported ? .on : .off
        ) { [weak self] _ in
            guard let self else { return }
            self.onlyUnimported.toggle()
            self.applyFilterAndReload()
            self.rebuildNavigationBarItems()
        }
        menuSections.append(UIMenu(title: "", options: .displayInline, children: [unimportedToggle]))

        // 3. View & Layout submenu (Square vs Aspect-Fit + 4 / 8 columns)
        let aspectActions = GalleryAspectMode.allCases.map { mode in
            UIAction(
                title: mode.title,
                image: UIImage(systemName: mode.systemImage),
                state: (mode == aspectMode) ? .on : .off
            ) { [weak self] _ in
                self?.setAspectMode(mode)
            }
        }
        let columnActions = GalleryGridColumns.transferColumns.map { cols in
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
        menuSections.append(UIMenu(title: "", options: .displayInline, children: [layoutSubmenu]))

        // 4. Dual SD Card Slot switcher (shown when both SD1 + SD2 are inserted)
        if let status = latestDeviceStatus,
           (source.linkType == .wifi || source.linkType == .usbPTP),
           status.sd1Inserted && status.sd2Inserted {
            let slotActions = SDSlot.allCases.map { slot in
                UIAction(
                    title: slot.displayName,
                    image: UIImage(systemName: "sdcard"),
                    state: (status.currentSlot == slot) ? .on : .off
                ) { [weak self] _ in
                    self?.switchSDSlot(to: slot)
                }
            }
            menuSections.append(UIMenu(title: L10n.tr("gallery.slot.menu_title"), options: .displayInline, children: slotActions))
        }

        // 5. Quick actions
        var quickActions: [UIAction] = [
            UIAction(title: L10n.tr("gallery.batch.select_unimported_items"), image: UIImage(systemName: "checkmark.circle.badge.plus")) { [weak self] _ in
                self?.selectUnimportedItems()
            },
            UIAction(title: L10n.tr("gallery.empty.no_photos.button"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.refreshCatalogFromCamera()
            }
        ]
        if source.linkType == .usbStorage {
            quickActions.append(UIAction(title: L10n.tr("gallery.action.change_folder"), image: UIImage(systemName: "folder")) { [weak self] _ in
                self?.presentFolderPicker()
            })
        } else {
            quickActions.append(UIAction(
                title: L10n.tr("gallery.action.disconnect_camera"),
                image: UIImage(systemName: "wifi.slash"),
                attributes: .destructive
            ) { [weak self] _ in
                self?.confirmAndDisconnect()
            })
        }
        menuSections.append(UIMenu(title: "", options: .displayInline, children: quickActions))

        let isFiltered = (activeFilter != .all || onlyUnimported)
        let filterIconName = isFiltered
            ? "line.3.horizontal.decrease.circle.fill"
            : "line.3.horizontal.decrease.circle"
        let filterBtn = UIBarButtonItem(
            image: UIImage(systemName: filterIconName),
            menu: UIMenu(children: menuSections)
        )
        filterBtn.tintColor = isFiltered ? .systemBlue : nil

        navigationItem.rightBarButtonItems = [selectBtn, filterBtn]
    }

    private func updateNavHeader() {
        let deviceTitle: String
        switch latestState {
        case .connected(let status):
            deviceTitle = status.friendlyName
        case .reconnecting, .connecting, .discovering:
            deviceTitle = latestDeviceStatus?.friendlyName ?? L10n.tr("gallery.header.reconnecting")
        case .error, .disconnected:
            deviceTitle = latestDeviceStatus?.friendlyName ?? L10n.tr("gallery.header.disconnected")
        case .awaitingCameraApproval:
            deviceTitle = latestDeviceStatus?.friendlyName ?? L10n.tr("gallery.header.awaiting_approval")
        }

        let unimportedCount = filteredItems.filter { !importedKeys.contains($0.dedupKey) }.count
        var parts: [String] = []
        if let status = latestDeviceStatus,
           status.sd1Inserted && status.sd2Inserted,
           let slot = status.currentSlot {
            parts.append(slot.displayName)
        }
        if activeFilter != .all {
            parts.append(activeFilter.title)
        }
        if onlyUnimported {
            parts.append(L10n.tr("filter.only_unimported_short"))
        }

        let subtitle: String
        if catalogLoading.isLoading {
            if filteredItems.isEmpty {
                subtitle = catalogLoading.message ?? L10n.tr("common.loading")
            } else if let total = catalogLoading.totalCount, total > 0 {
                parts.append(L10n.tr("gallery.header.loading_ratio", allItems.count, total))
                subtitle = parts.joined(separator: " · ")
            } else {
                parts.append(L10n.tr("gallery.header.loading_items", allItems.count))
                subtitle = parts.joined(separator: " · ")
            }
        } else {
            parts.append(L10n.tr("grid.section.items_count", filteredItems.count))
            if !onlyUnimported {
                parts.append(L10n.tr("gallery.header.unimported_count", unimportedCount))
            }
            subtitle = parts.joined(separator: " · ")
        }

        navigationItem.setAdaptiveTitle(deviceTitle, subtitle: subtitle, fallbackView: navSubtitleFallback)
    }

    // MARK: - State & Data Rendering

    private func handleConnectionState(_ state: CameraConnectionState) {
        let wasConnected = latestState.isConnected
        latestState = state
        if case .connected(let status) = state {
            latestDeviceStatus = status
        }
        updateNavHeader()
        rebuildNavigationBarItems()
        updateEmptyState()

        if wasConnected, case .disconnected(let reason) = state {
            showGlassToast(reason ?? L10n.tr("gallery.toast.disconnected"))
        }
    }

    private func updateItems(_ items: [CameraPhotoItem]) {
        allItems = items
        itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let validIDs = Set(items.map(\.id))
        selectedIDs = selectedIDs.intersection(validIDs)
        applyFilterAndReload()
    }

    private func computePlaceholderRange() -> Range<Int> {
        guard activeFilter == .all && !onlyUnimported && catalogLoading.isLoading else {
            return 0..<0
        }
        let rawTotal = catalogLoading.totalCount ?? latestDeviceStatus?.totalContentCount ?? 0
        if rawTotal > allItems.count {
            return allItems.count..<min(rawTotal, allItems.count + 2500)
        }
        if rawTotal == 0 && allItems.isEmpty {
            return 0..<24
        }
        return 0..<0
    }

    private func updateCatalogProgressBar() {
        let total = catalogLoading.totalCount ?? latestDeviceStatus?.totalContentCount ?? 0
        guard catalogLoading.isLoading, total > 0 else {
            catalogProgressView.isHidden = true
            catalogProgressView.setProgress(0, animated: false)
            return
        }
        let fraction = Float(min(allItems.count, total)) / Float(total)
        let wasHidden = catalogProgressView.isHidden
        catalogProgressView.isHidden = false
        catalogProgressView.setProgress(fraction, animated: !wasHidden)
    }

    private func updateCatalogLoading(_ progress: CatalogLoadingProgress) {
        let wasLoading = catalogLoading.isLoading
        catalogLoading = progress
        updateCatalogProgressBar()
        updateNavHeader()
        if computePlaceholderRange() != lastRenderedPlaceholderRange {
            applyFilterAndReload()
        } else if filteredItems.isEmpty {
            updateEmptyState()
        }
        if wasLoading && !progress.isLoading {
            reconfigureVisibleCells()
        }
    }

    private func applyFilterAndReload() {
        filteredItems = allItems.filter { item in
            let matchesFormat: Bool
            switch activeFilter {
            case .all:
                matchesFormat = true
            case .raw:
                matchesFormat = item.format.hasRAW
            case .jpeg:
                matchesFormat = item.format.hasJPG
            case .video:
                matchesFormat = (item.format == .video)
            }
            if !matchesFormat { return false }
            if onlyUnimported {
                return !importedKeys.contains(item.dedupKey)
            }
            return true
        }

        dateSections = GalleryDateGrouping.group(filteredItems, dateOf: \.captureDate)
        lastRenderedPlaceholderRange = computePlaceholderRange()

        updateCatalogProgressBar()
        updateNavHeader()
        updateEmptyState()

        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        for section in dateSections {
            snapshot.appendSections([section.key])
            snapshot.appendItems(section.items.map(\.id), toSection: section.key)
        }
        if !lastRenderedPlaceholderRange.isEmpty {
            snapshot.appendSections([Self.placeholderSectionKey])
            snapshot.appendItems(
                lastRenderedPlaceholderRange.map { "\(Self.placeholderIDPrefix)\($0)" },
                toSection: Self.placeholderSectionKey
            )
        }
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func updateEmptyState() {
        guard filteredItems.isEmpty && lastRenderedPlaceholderRange.isEmpty else {
            emptyStateView.isHidden = true
            emptySpinner.stopAnimating()
            return
        }

        emptyStateView.isHidden = false
        let symCfg = UIImage.SymbolConfiguration(pointSize: 42, weight: .regular)

        if catalogLoading.isLoading {
            emptySpinner.isHidden = false
            emptySpinner.startAnimating()
            emptyIconView.isHidden = true
            emptyTitleLabel.text = catalogLoading.message ?? L10n.tr("gallery.loading_media")
            if let total = catalogLoading.totalCount, total > 0 {
                emptySubtitleLabel.text = L10n.tr("gallery.empty.loading_media_count", total)
            } else {
                emptySubtitleLabel.text = L10n.tr("gallery.empty.loading_media_generic")
            }
            emptyActionButton.isHidden = true
            return
        }

        emptySpinner.stopAnimating()
        emptySpinner.isHidden = true
        emptyIconView.isHidden = false
        emptyActionButton.isHidden = false

        if !latestState.isConnected {
            emptyIconView.image = UIImage(systemName: "wifi.exclamationmark", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("gallery.empty.disconnected.title")
            emptySubtitleLabel.text = latestState.statusSummary
            LiquidGlass.configure(emptyActionButton, title: L10n.tr("gallery.empty.disconnected.button"), systemImage: "arrow.uturn.backward", role: .prominent, tint: .systemBlue)
            return
        }

        if !allItems.isEmpty && (activeFilter != .all || onlyUnimported) {
            emptyIconView.image = UIImage(systemName: "line.3.horizontal.decrease.circle", withConfiguration: symCfg)
            var tags: [String] = []
            if activeFilter != .all { tags.append(activeFilter.title) }
            if onlyUnimported { tags.append(L10n.tr("filter.unimported_tag")) }
            emptyTitleLabel.text = L10n.tr("gallery.empty.filtered_media.title", tags.joined(separator: " · "))
            emptySubtitleLabel.text = L10n.tr("gallery.empty.filtered_media.subtitle", allItems.count)
            LiquidGlass.configure(emptyActionButton, title: L10n.tr("common.show_all"), systemImage: "photo.stack", role: .prominent, tint: .systemBlue)
            return
        }

        emptyIconView.image = UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: symCfg)
        emptyTitleLabel.text = L10n.tr("gallery.empty.no_media.title")
        emptySubtitleLabel.text = (latestDeviceStatus?.sd1Inserted == true && latestDeviceStatus?.sd2Inserted == true)
            ? L10n.tr("gallery.empty.no_media.subtitle_dual")
            : L10n.tr("gallery.empty.no_media.subtitle_single")
        LiquidGlass.configure(emptyActionButton, title: L10n.tr("gallery.empty.no_photos.button"), systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
    }

    private func refreshTransferBar() {
        if isSelectionMode {
            let hasSelection = !selectedIDs.isEmpty
            if hasSelection != lastBatchMenuHadSelection {
                lastBatchMenuHadSelection = hasSelection
                rebuildNavigationBarItems()
            }
        }
        if isTransferring {
            setTransferBarVisible(true)
            return
        }
        let selectedItems = filteredItems.filter { selectedIDs.contains($0.id) }
        if selectedItems.isEmpty {
            setTransferBarVisible(false)
        } else {
            let bytes = selectedItems.reduce(Int64(0)) { $0 + $1.totalBytes(for: importPreference) }
            let hasPair = selectedItems.contains { $0.format == .rawPlusJpg }
            transferBar.updateSelection(
                count: selectedItems.count,
                totalBytes: bytes,
                preference: importPreference,
                showFormatSelector: hasPair
            )
            setTransferBarVisible(true)
        }
    }

    private func setTransferBarVisible(_ visible: Bool) {
        guard isTransferBarShown != visible else { return }
        isTransferBarShown = visible
        if visible, transferBar.isHidden {
            transferBar.isHidden = false
            transferBar.alpha = 0
            transferBar.transform = CGAffineTransform(translationX: 0, y: 20).scaledBy(x: 0.96, y: 0.96)
        }
        view.setNeedsLayout()
        UIView.animate(
            withDuration: 0.34,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.3,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.transferBar.alpha = visible ? 1 : 0
            self.transferBar.transform = visible
                ? .identity
                : CGAffineTransform(translationX: 0, y: 20).scaledBy(x: 0.96, y: 0.96)
            self.view.layoutIfNeeded()
        } completion: { _ in
            guard !self.isTransferBarShown else { return }
            self.transferBar.isHidden = true
            self.transferBar.transform = .identity
        }
    }

    // MARK: - User Actions

    @objc private func didTapToggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedIDs.removeAll()
        }
        rebuildNavigationBarItems()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func toggleSelectionForDateSection(key: String) {
        guard let section = dateSections.first(where: { $0.key == key }) else { return }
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
        refreshTransferBar()
    }

    @objc private func didTapDisconnectOrClose() {
        confirmAndDisconnect()
    }

    private func confirmAndDisconnect() {
        guard !isTransferring else {
            showGlassToast(L10n.tr("gallery.toast.transfer_in_progress_disconnect"))
            return
        }
        endScrollDemand()
        cancelAllPrefetches()
        Task { [weak self] in
            guard let self else { return }
            await self.source.disconnect()
            self.hub.activeConnectedSource = nil
            self.onDisconnected?()
        }
    }

    private func selectUnimportedItems() {
        let targets = filteredItems.filter { !importedKeys.contains($0.dedupKey) }
        guard !targets.isEmpty else {
            showGlassToast(L10n.tr("gallery.toast.no_unimported_items"))
            return
        }
        isSelectionMode = true
        selectedIDs = Set(targets.map(\.id))
        haptic.selectionChanged()
        rebuildNavigationBarItems()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func selectAllItems() {
        guard !filteredItems.isEmpty else { return }
        isSelectionMode = true
        selectedIDs = Set(filteredItems.map(\.id))
        haptic.selectionChanged()
        rebuildNavigationBarItems()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func clearSelection() {
        selectedIDs.removeAll()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func switchSDSlot(to slot: SDSlot) {
        guard !isTransferring else {
            showGlassToast(L10n.tr("gallery.toast.transfer_in_progress_slot"))
            return
        }
        cancelAllPrefetches()
        selectedIDs.removeAll()
        updateItems([])
        updateCatalogLoading(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: L10n.tr("gallery.slot.switching", slot.displayName))
        )
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.source.switchSDSlot(slot)
                _ = try await self.source.refreshPhotoList()
                self.showGlassToast(L10n.tr("gallery.slot.switched", slot.displayName))
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast(L10n.tr("gallery.slot.switch_failed", error.localizedDescription))
            }
        }
    }

    private func refreshCatalogFromCamera() {
        guard latestState.isConnected else {
            onDisconnected?()
            return
        }
        guard !isTransferring else {
            showGlassToast(L10n.tr("gallery.toast.transfer_in_progress_disconnect"))
            return
        }
        cancelAllPrefetches()
        Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await self.source.refreshPhotoList()
                self.updateItems(items)
                self.reconfigureVisibleCells()
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast(L10n.tr("gallery.toast.refresh_failed", error.localizedDescription))
            }
        }
    }

    @objc private func didPullRefresh() {
        Task { [weak self] in
            guard let self else { return }
            defer { self.refreshControl.endRefreshing() }
            guard self.latestState.isConnected, !self.isTransferring else { return }
            self.cancelAllPrefetches()
            do {
                let items = try await self.source.refreshPhotoList()
                self.updateItems(items)
                self.reconfigureVisibleCells()
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast(L10n.tr("gallery.toast.refresh_failed", error.localizedDescription))
            }
        }
    }

    @objc private func didTapEmptyAction() {
        if !latestState.isConnected {
            confirmAndDisconnect()
            return
        }
        if !allItems.isEmpty && (activeFilter != .all || onlyUnimported) {
            activeFilter = .all
            onlyUnimported = false
            applyFilterAndReload()
            rebuildNavigationBarItems()
            return
        }
        refreshCatalogFromCamera()
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let pt = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: pt),
              let itemID = dataSource.itemIdentifier(for: indexPath),
              !Self.isPlaceholderID(itemID) else { return }
        if !isSelectionMode {
            isSelectionMode = true
            rebuildNavigationBarItems()
        }
        selectedIDs.insert(itemID)
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshVisibleDateHeaders()
        refreshTransferBar()
    }

    private func presentFolderPicker() {
        guard !isTransferring else {
            showGlassToast(L10n.tr("gallery.toast.transfer_in_progress_disconnect"))
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    // MARK: - Batch & Single Import

    private func startBatchImport() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty, !isTransferring else { return }

        let pref = importPreference
        let expectedBytes = chosen.reduce(Int64(0)) { $0 + $1.totalBytes(for: pref) }
        isTransferring = true
        transferBar.beginTransfer(
            totalItems: chosen.count,
            totalBytes: expectedBytes,
            firstFilename: chosen[0].primaryFilename
        )
        setTransferBarVisible(true)
        UIApplication.shared.isIdleTimerDisabled = true

        let activeSrc = source

        Task { [weak self] in
            guard let self else { return }
            let result = await self.hub.transferCoordinator.importBatch(
                items: chosen,
                from: activeSrc,
                preference: pref,
                onProgress: { [weak self] snapshot in
                    Task { @MainActor [weak self] in
                        self?.transferBar.updateTransferProgress(snapshot)
                    }
                },
                onItemImported: { [weak self] item in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.importedKeys.insert(item.dedupKey)
                        self.selectedIDs.remove(item.id)
                        self.reconfigureItem(item.id)
                    }
                }
            )

            UIApplication.shared.isIdleTimerDisabled = false
            self.isTransferring = false
            self.applyFilterAndReload()
            self.refreshTransferBar()

            let avgMBs = result.averageBytesPerSecond / (1024.0 * 1024.0)
            if result.cancelled {
                self.showGlassToast(L10n.tr("gallery.toast.import_cancelled_items", result.succeeded))
            } else if result.failed == 0 {
                self.notificationHaptic.notificationOccurred(.success)
                self.showGlassToast(L10n.tr("gallery.toast.import_success_items", result.succeeded, avgMBs))
            } else {
                self.notificationHaptic.notificationOccurred(.warning)
                self.showGlassToast(L10n.tr("gallery.toast.import_partial_short", result.succeeded, result.failed))
            }
        }
    }

    private func importSingleItem(_ item: CameraPhotoItem, preference: ImportFormatPreference) async -> Bool {
        let transferToken = source.beginDemand(.transfer)
        defer { source.endDemand(transferToken) }
        do {
            let downloaded = try await source.downloadOriginalFiles(
                for: item,
                preference: preference,
                onBytesProgress: nil
            )
            try await PhotoLibraryImporter.shared.importToPhotos(downloaded)
            await ImportHistoryStore.shared.markImported(item)
            importedKeys.insert(item.dedupKey)
            reconfigureItem(item.id)
            updateNavHeader()
            notificationHaptic.notificationOccurred(.success)
            return true
        } catch {
            DebugLogger.shared.error("Import", "单张导入失败 \(item.primaryFilename): \(error.localizedDescription)")
            showGlassToast(L10n.tr("gallery.toast.single_import_failed", error.localizedDescription))
            return false
        }
    }

    // MARK: - Cell & Demand Helpers

    private func reconfigureVisibleCells() {
        var snapshot = dataSource.snapshot()
        let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap { ip -> String? in
            guard let id = dataSource.itemIdentifier(for: ip), !Self.isPlaceholderID(id) else { return nil }
            return id
        }
        guard !visibleIDs.isEmpty else { return }
        snapshot.reconfigureItems(visibleIDs)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func refreshVisibleDateHeaders() {
        let visibleHeaderIPs = collectionView.indexPathsForVisibleSupplementaryElements(
            ofKind: UICollectionView.elementKindSectionHeader
        )
        for ip in visibleHeaderIPs {
            guard let header = collectionView.supplementaryView(
                forElementKind: UICollectionView.elementKindSectionHeader,
                at: ip
            ) as? GalleryDateHeaderView else { continue }
            if dataSource.sectionIdentifier(for: ip.section) == Self.placeholderSectionKey {
                let title = dateSections.isEmpty
                    ? (catalogLoading.message ?? L10n.tr("gallery.placeholder.syncing_latest"))
                    : L10n.tr("gallery.placeholder.loading_more")
                header.configure(title: title, count: lastRenderedPlaceholderRange.count)
            } else if ip.section < dateSections.count {
                configureDateHeader(header, for: dateSections[ip.section])
            }
        }
    }

    private func reconfigureItem(_ itemID: String) {
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(itemID) != nil {
            snapshot.reconfigureItems([itemID])
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    private func beginScrollDemand() {
        guard scrollDemandToken == nil else { return }
        scrollDemandToken = source.beginDemand(.scrolling)
        cancelAllPrefetches()
    }

    private func endScrollDemand() {
        let hadToken = (scrollDemandToken != nil)
        if let token = scrollDemandToken {
            source.endDemand(token)
        }
        scrollDemandToken = nil
        if hadToken && !isPinchZooming && !isTransferring {
            reconfigureVisibleCells()
        }
    }
}

// MARK: - UICollectionViewDelegate & Prefetching

extension MainGalleryViewController: UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        (cell as? PhotoGridCell)?.cancelPendingLoad()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        beginScrollDemand()
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            endScrollDemand()
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        endScrollDemand()
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
              let item = itemsByID[itemID] else { return }

        if isSelectionMode {
            if selectedIDs.contains(item.id) {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
            haptic.selectionChanged()
            reconfigureItem(item.id)
            refreshVisibleDateHeaders()
            refreshTransferBar()
            return
        }

        let initialIdx = filteredItems.firstIndex(where: { $0.id == item.id }) ?? 0
        endScrollDemand()
        cancelAllPrefetches()
        let previewSource = source
        let previewDemandToken = previewSource.beginDemand(.preview)

        let previewVC = PhotoPreviewPagerViewController(
            items: filteredItems,
            initialIndex: initialIdx,
            source: previewSource,
            preference: importPreference,
            isSelected: { [weak self] id in
                self?.selectedIDs.contains(id) ?? false
            },
            isImported: { [weak self] candidate in
                guard let self else { return false }
                return self.importedKeys.contains(candidate.dedupKey)
            },
            onToggleSelection: { [weak self] toggled in
                guard let self else { return }
                if self.selectedIDs.contains(toggled.id) {
                    self.selectedIDs.remove(toggled.id)
                } else {
                    self.selectedIDs.insert(toggled.id)
                }
                self.reconfigureItem(toggled.id)
                self.refreshVisibleDateHeaders()
                self.refreshTransferBar()
            },
            onFormatPreferenceChanged: { [weak self] pref in
                self?.importPreference = pref
                pref.save()
                self?.refreshTransferBar()
            },
            onImportSingle: { [weak self] single, pref in
                guard let self else { return false }
                return await self.importSingleItem(single, preference: pref)
            },
            onThumbnailHealed: { [weak self] healedID in
                self?.reconfigureItem(healedID)
            },
            onDismiss: { [weak self] in
                previewSource.endDemand(previewDemandToken)
                self?.reconfigureVisibleCells()
            }
        )
        let nav = UINavigationController(rootViewController: previewVC)
        nav.modalPresentationStyle = .overFullScreen
        nav.modalPresentationCapturesStatusBarAppearance = true
        present(nav, animated: true)
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !isTransferring, scrollDemandToken == nil else { return }
        let activeSrc = source
        for ip in indexPaths.prefix(8) {
            guard let itemID = dataSource.itemIdentifier(for: ip),
                  let item = itemsByID[itemID] else { continue }
            let cacheKey = "tn-\(item.dedupKey)"
            if ImageThumbnailCache.shared.memoryImage(forKey: cacheKey) != nil { continue }
            if prefetchTasks[item.id] != nil { continue }

            let dedupKey = item.dedupKey
            let task = Task(priority: .background) { [weak self] in
                if await ImageThumbnailCache.shared.loadDiskListThumbnail(forDedupKey: dedupKey, memoryKey: cacheKey) == nil,
                   !Task.isCancelled,
                   let img = try? await activeSrc.loadThumbnailImage(for: item, highPriority: false),
                   !Task.isCancelled {
                    ImageThumbnailCache.shared.storeListThumbnail(image: img, memoryKey: cacheKey, dedupKey: dedupKey)
                }
                await MainActor.run { [weak self] in
                    _ = self?.prefetchTasks.removeValue(forKey: item.id)
                }
            }
            prefetchTasks[item.id] = task
        }
    }

    public func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for ip in indexPaths {
            guard let id = dataSource.itemIdentifier(for: ip) else { continue }
            prefetchTasks[id]?.cancel()
            prefetchTasks.removeValue(forKey: id)
        }
    }
}

// MARK: - UIDocumentPickerDelegate (Change Folder for USB External Storage)

extension MainGalleryViewController: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let folderURL = urls.first else { return }
        cancelAllPrefetches()
        selectedIDs.removeAll()
        hub.usbStorageSource.mountFolder(url: folderURL)
        updateItems([])
        updateCatalogLoading(CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: L10n.tr("gallery.loading_media")))
        Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await self.hub.usbStorageSource.refreshPhotoList()
                self.updateItems(items)
                self.showGlassToast(L10n.tr("gallery.toast.folder_switched", items.count))
            } catch {
                self.updateCatalogLoading(.idle)
                DebugLogger.shared.error("USBStorage", "读取目录失败: \(error.localizedDescription)")
                self.showGlassToast(L10n.tr("usb_flow.toast.folder_failed", error.localizedDescription))
            }
        }
    }
}

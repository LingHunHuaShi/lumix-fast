import UIKit
import UniformTypeIdentifiers

/// Connected camera photo transfer gallery adhering cleanly to iOS HIG / iOS 26 Liquid Glass:
/// - Full-bleed edge-to-edge `UICollectionView` photo grid with zero stacked top filter/status chrome.
/// - All format filtering, dual SD card slot switching, and quick-selection actions live in native
///   Navigation Bar pull-down `UIMenu` popups.
/// - No permanent bottom debug drawer (Debug Logs live cleanly inside the **设置** tab).
@MainActor
public final class MainGalleryViewController: UIViewController {
    // MARK: - Dependencies

    private let hub: CameraSessionHub
    private let source: any CameraPhotoSource
    private let onDisconnected: (() -> Void)?

    // MARK: - State

    private var allItems: [CameraPhotoItem] = []
    private var filteredItems: [CameraPhotoItem] = []
    private var itemsByID: [String: CameraPhotoItem] = [:]
    private var importedKeys: Set<String> = []
    private var selectedIDs: Set<String> = []

    private var activeFilter: PhotoFilter = .all
    private var importPreference: ImportFormatPreference = .originalAll
    private var isSelectionMode = false
    private var isTransferring = false
    private var isTransferBarShown = false
    private var latestState: CameraConnectionState = .disconnected(reason: nil)
    private var latestDeviceStatus: CameraDeviceStatus?
    private var catalogLoading: CatalogLoadingProgress = .idle

    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var scrollDemandToken: UUID?
    private nonisolated(unsafe) var historyResetObserver: (any NSObjectProtocol)?

    private let haptic = UISelectionFeedbackGenerator()
    private let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - Native Navigation Bar Title View

    private let navTitleView = GalleryNavTitleView()

    // MARK: - Content Hierarchy

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let refreshControl = UIRefreshControl()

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
        let b = LiquidGlass.makeButton(title: "刷新照片", systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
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
        navigationItem.titleView = navTitleView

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
        let bottomInset: CGFloat = isTransferBarShown ? max(116, transferBar.bounds.height + 20) : 16
        if abs(collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    // MARK: - Setup

    private func setupCollectionView() {
        let layout = UICollectionViewCompositionalLayout { _, env in
            let width = env.container.effectiveContentSize.width
            let columns: Int = width >= 410 ? 4 : 3
            let spacing: CGFloat = 3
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
            section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 3, bottom: 12, trailing: 3)
            return section
        }

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuseIdentifier)
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.alwaysBounceVertical = true
        collectionView.refreshControl = refreshControl
        refreshControl.addTarget(self, action: #selector(didPullRefresh), for: .valueChanged)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        collectionView.addGestureRecognizer(longPress)

        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] cv, indexPath, itemID in
            guard let cell = cv.dequeueReusableCell(
                withReuseIdentifier: PhotoGridCell.reuseIdentifier,
                for: indexPath
            ) as? PhotoGridCell,
                  let self,
                  let item = self.itemsByID[itemID] else {
                return UICollectionViewCell()
            }
            let imported = self.importedKeys.contains(item.dedupKey)
            let selected = self.selectedIDs.contains(item.id)
            cell.configure(
                with: item,
                isImported: imported,
                isSelectionMode: self.isSelectionMode,
                isItemSelected: selected,
                source: self.source
            )
            return cell
        }
    }

    private func setupLayout() {
        view.addSubview(collectionView)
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

            emptyStateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -16),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor),
            emptyActionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),

            transferBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            transferBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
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
        // Use cached catalog immediately if already populated (e.g. USB Storage attachFolder or tab re-entry).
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
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: "正在读取相机照片...")
        )
        do {
            let items = try await source.refreshPhotoList()
            updateItems(items)
        } catch {
            updateCatalogLoading(.idle)
            DebugLogger.shared.error("Gallery", "加载相机照片列表失败: \(error.localizedDescription)")
            showGlassToast("加载失败: \(error.localizedDescription)")
            updateEmptyState()
        }
    }

    // MARK: - Native iOS Navigation Bar & Popup Menus

    private func rebuildNavigationBarItems() {
        // Left item: Disconnect / Change Folder in browse mode, OR batch selection popup menu in selection mode.
        if isSelectionMode {
            let selectUnimported = UIAction(
                title: "仅选未传照片",
                image: UIImage(systemName: "sparkles")
            ) { [weak self] _ in
                self?.selectUnimportedItems()
            }
            let selectAll = UIAction(
                title: "全选当前列表",
                image: UIImage(systemName: "checkmark.circle")
            ) { [weak self] _ in
                self?.selectAllItems()
            }
            let clearSel = UIAction(
                title: "清空已选",
                image: UIImage(systemName: "xmark.circle"),
                attributes: selectedIDs.isEmpty ? [.disabled] : []
            ) { [weak self] _ in
                self?.clearSelection()
            }
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "批量",
                menu: UIMenu(title: "批量选择", children: [selectUnimported, selectAll, clearSel])
            )
        } else if source.linkType == .usbStorage {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "返回",
                style: .plain,
                target: self,
                action: #selector(didTapDisconnectOrClose)
            )
        } else {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "断开",
                style: .plain,
                target: self,
                action: #selector(didTapDisconnectOrClose)
            )
        }

        // Right items: Select/Done + Native Filter & Slot Popup Menu
        let selectBtn = UIBarButtonItem(
            title: isSelectionMode ? "完成" : "选择",
            style: isSelectionMode ? .done : .plain,
            target: self,
            action: #selector(didTapToggleSelectionMode)
        )

        var menuSections: [UIMenuElement] = []

        // 1. Format Filter section (native iOS checkmarked popup menu!)
        let filterActions = PhotoFilter.allCases.map { filter in
            UIAction(
                title: filter.title,
                state: (filter == activeFilter) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeFilter != filter else { return }
                self.activeFilter = filter
                self.applyFilterAndReload()
                self.rebuildNavigationBarItems()
            }
        }
        menuSections.append(UIMenu(title: "格式筛选", options: .displayInline, children: filterActions))

        // 2. Dual SD Card Slot switcher (shown dynamically when camera has SD1 + SD2 inserted)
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
            menuSections.append(UIMenu(title: "存储卡槽", options: .displayInline, children: slotActions))
        }

        // 3. Quick actions section
        var quickActions: [UIAction] = [
            UIAction(title: "仅选未传照片", image: UIImage(systemName: "checkmark.circle.badge.plus")) { [weak self] _ in
                self?.selectUnimportedItems()
            },
            UIAction(title: "刷新照片列表", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.refreshCatalogFromCamera()
            }
        ]
        if source.linkType == .usbStorage {
            quickActions.append(UIAction(title: "更换 SD 卡 / 目录", image: UIImage(systemName: "folder")) { [weak self] _ in
                self?.presentFolderPicker()
            })
        } else {
            quickActions.append(UIAction(
                title: "断开相机连接",
                image: UIImage(systemName: "wifi.slash"),
                attributes: .destructive
            ) { [weak self] _ in
                self?.confirmAndDisconnect()
            })
        }
        menuSections.append(UIMenu(title: "", options: .displayInline, children: quickActions))

        let isFiltered = (activeFilter != .all)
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
        let dotColor: UIColor
        switch latestState {
        case .connected(let status):
            deviceTitle = status.friendlyName
            dotColor = .systemGreen
        case .reconnecting, .connecting, .discovering:
            deviceTitle = latestDeviceStatus?.friendlyName ?? "正在重连"
            dotColor = .systemOrange
        case .error, .disconnected:
            deviceTitle = latestDeviceStatus?.friendlyName ?? "连接已断开"
            dotColor = .systemRed
        case .awaitingCameraApproval:
            deviceTitle = latestDeviceStatus?.friendlyName ?? "等待相机确认"
            dotColor = .systemYellow
        }

        let unimportedCount = filteredItems.filter { !importedKeys.contains($0.dedupKey) }.count
        var parts: [String] = []
        if let status = latestDeviceStatus,
           status.sd1Inserted && status.sd2Inserted,
           let slot = status.currentSlot {
            parts.append(slot.displayName)
        }
        if activeFilter != .all {
            parts.append("筛选:\(activeFilter.title)")
        }

        let subtitle: String
        if catalogLoading.isLoading {
            if filteredItems.isEmpty {
                subtitle = catalogLoading.message ?? "正在加载..."
            } else if let total = catalogLoading.totalCount, total > 0 {
                parts.append("加载 \(allItems.count)/\(total)")
                subtitle = parts.joined(separator: " · ")
            } else {
                parts.append("加载 \(allItems.count) 张")
                subtitle = parts.joined(separator: " · ")
            }
        } else {
            parts.append("共 \(filteredItems.count) 张")
            parts.append("未传 \(unimportedCount)")
            subtitle = parts.joined(separator: " · ")
        }

        navTitleView.configure(
            title: deviceTitle,
            subtitle: subtitle,
            dotColor: dotColor,
            isLoading: catalogLoading.isLoading
        )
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
            showGlassToast(reason ?? "相机连接已断开")
        }
    }

    private func updateItems(_ items: [CameraPhotoItem]) {
        allItems = items
        itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let validIDs = Set(items.map(\.id))
        selectedIDs = selectedIDs.intersection(validIDs)
        applyFilterAndReload()
    }

    private func updateCatalogLoading(_ progress: CatalogLoadingProgress) {
        catalogLoading = progress
        updateNavHeader()
        if filteredItems.isEmpty {
            updateEmptyState()
        }
    }

    private func applyFilterAndReload() {
        filteredItems = allItems.filter { item in
            switch activeFilter {
            case .all:
                return true
            case .unimported:
                return !importedKeys.contains(item.dedupKey)
            case .jpg:
                return item.format.hasJPG
            case .raw:
                return item.format.hasRAW
            case .rawPlusJpg:
                return item.format == .rawPlusJpg
            }
        }

        updateNavHeader()
        updateEmptyState()

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(filteredItems.map(\.id), toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshTransferBar()
    }

    private func updateEmptyState() {
        guard filteredItems.isEmpty else {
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
            emptyTitleLabel.text = catalogLoading.message ?? "正在读取相机照片..."
            if let total = catalogLoading.totalCount, total > 0 {
                emptySubtitleLabel.text = "共检测到 \(total) 张照片，正在优先加载最新首屏..."
            } else {
                emptySubtitleLabel.text = "请保持连接稳定，马上呈现缩略图。"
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
            emptyTitleLabel.text = "相机连接已断开"
            emptySubtitleLabel.text = latestState.statusSummary
            LiquidGlass.configure(emptyActionButton, title: "返回重新连接", systemImage: "arrow.uturn.backward", role: .prominent, tint: .systemBlue)
            return
        }

        if !allItems.isEmpty && activeFilter != .all {
            emptyIconView.image = UIImage(systemName: "line.3.horizontal.decrease.circle", withConfiguration: symCfg)
            emptyTitleLabel.text = "当前筛选下没有「\(activeFilter.title)」照片"
            emptySubtitleLabel.text = "当前目录共有 \(allItems.count) 张照片，点下方恢复显示全部。"
            LiquidGlass.configure(emptyActionButton, title: "显示全部照片", systemImage: "photo.stack", role: .prominent, tint: .systemBlue)
            return
        }

        emptyIconView.image = UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: symCfg)
        emptyTitleLabel.text = "当前卡槽暂无照片"
        emptySubtitleLabel.text = (latestDeviceStatus?.sd1Inserted == true && latestDeviceStatus?.sd2Inserted == true)
            ? "可在右上角筛选菜单中切换到另一张 SD 卡槽，或下拉刷新。"
            : "拍摄照片后下拉页面即可刷新列表。"
        LiquidGlass.configure(emptyActionButton, title: "刷新列表", systemImage: "arrow.clockwise", role: .prominent, tint: .systemBlue)
    }

    private func refreshTransferBar() {
        if isSelectionMode {
            rebuildNavigationBarItems()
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
            transferBar.updateSelection(count: selectedItems.count, totalBytes: bytes, preference: importPreference)
            setTransferBarVisible(true)
        }
    }

    private func setTransferBarVisible(_ visible: Bool) {
        guard isTransferBarShown != visible else { return }
        isTransferBarShown = visible
        if visible, transferBar.isHidden {
            transferBar.isHidden = false
            transferBar.alpha = 0
            transferBar.transform = CGAffineTransform(translationX: 0, y: 24).scaledBy(x: 0.96, y: 0.96)
        }
        view.setNeedsLayout()
        UIView.animate(
            withDuration: 0.36,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.3,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.transferBar.alpha = visible ? 1 : 0
            self.transferBar.transform = visible
                ? .identity
                : CGAffineTransform(translationX: 0, y: 24).scaledBy(x: 0.96, y: 0.96)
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
        refreshTransferBar()
    }

    @objc private func didTapDisconnectOrClose() {
        confirmAndDisconnect()
    }

    private func confirmAndDisconnect() {
        guard !isTransferring else {
            showGlassToast("正在传输中，请先等待完成或点击取消")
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
            showGlassToast("当前筛选下没有未导入的照片")
            return
        }
        isSelectionMode = true
        selectedIDs = Set(targets.map(\.id))
        haptic.selectionChanged()
        rebuildNavigationBarItems()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    private func selectAllItems() {
        guard !filteredItems.isEmpty else { return }
        isSelectionMode = true
        selectedIDs = Set(filteredItems.map(\.id))
        haptic.selectionChanged()
        rebuildNavigationBarItems()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    private func clearSelection() {
        selectedIDs.removeAll()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    private func switchSDSlot(to slot: SDSlot) {
        guard !isTransferring else {
            showGlassToast("正在传输中，无法切换卡槽")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            self.updateCatalogLoading(
                CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: "正在切换到 \(slot.displayName)...")
            )
            do {
                try await self.source.switchSDSlot(slot)
                self.selectedIDs.removeAll()
                _ = try await self.source.refreshPhotoList()
                self.showGlassToast("已切换到 \(slot.displayName)")
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast("切卡槽失败: \(error.localizedDescription)")
            }
        }
    }

    private func refreshCatalogFromCamera() {
        guard latestState.isConnected else {
            onDisconnected?()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.source.refreshPhotoList()
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast("刷新失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func didPullRefresh() {
        Task { [weak self] in
            guard let self else { return }
            defer { self.refreshControl.endRefreshing() }
            guard self.latestState.isConnected else { return }
            do {
                _ = try await self.source.refreshPhotoList()
            } catch {
                self.updateCatalogLoading(.idle)
                self.showGlassToast("刷新失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func didTapEmptyAction() {
        if !latestState.isConnected {
            confirmAndDisconnect()
            return
        }
        if !allItems.isEmpty && activeFilter != .all {
            activeFilter = .all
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
              indexPath.item < filteredItems.count else { return }
        let item = filteredItems[indexPath.item]
        if !isSelectionMode {
            isSelectionMode = true
            rebuildNavigationBarItems()
        }
        selectedIDs.insert(item.id)
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    private func presentFolderPicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    // MARK: - Batch & Single Import

    private func startBatchImport() {
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty, !isTransferring else { return }

        isTransferring = true
        setTransferBarVisible(true)
        UIApplication.shared.isIdleTimerDisabled = true

        let pref = importPreference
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
                self.showGlassToast("已取消传输（已导入 \(result.succeeded) 张）")
            } else if result.failed == 0 {
                self.notificationHaptic.notificationOccurred(.success)
                self.showGlassToast(String(format: "成功导入 %d 张 · 平均 %.1f MB/s", result.succeeded, avgMBs))
            } else {
                self.notificationHaptic.notificationOccurred(.warning)
                self.showGlassToast("导入完成: 成功 \(result.succeeded) / 失败 \(result.failed)（可在「设置 → Debug 日志」查看详情）")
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
            showGlassToast("导入失败: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Cell & Demand Helpers

    private func reconfigureVisibleCells() {
        var snapshot = dataSource.snapshot()
        let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        snapshot.reconfigureItems(visibleIDs)
        dataSource.apply(snapshot, animatingDifferences: false)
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
        if let token = scrollDemandToken {
            source.endDemand(token)
        }
        scrollDemandToken = nil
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
        guard indexPath.item < filteredItems.count else { return }
        let item = filteredItems[indexPath.item]

        if isSelectionMode {
            if selectedIDs.contains(item.id) {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
            haptic.selectionChanged()
            reconfigureItem(item.id)
            refreshTransferBar()
            return
        }

        endScrollDemand()
        cancelAllPrefetches()
        let previewSource = source
        let previewDemandToken = previewSource.beginDemand(.preview)

        let previewVC = PhotoPreviewPagerViewController(
            items: filteredItems,
            initialIndex: indexPath.item,
            source: previewSource,
            preference: importPreference,
            isSelected: { [weak self] id in
                self?.selectedIDs.contains(id) ?? false
            },
            onToggleSelection: { [weak self] toggled in
                guard let self else { return }
                if self.selectedIDs.contains(toggled.id) {
                    self.selectedIDs.remove(toggled.id)
                } else {
                    self.selectedIDs.insert(toggled.id)
                }
                self.reconfigureItem(toggled.id)
                self.refreshTransferBar()
            },
            onFormatPreferenceChanged: { [weak self] pref in
                self?.importPreference = pref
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
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true)
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !isTransferring, scrollDemandToken == nil else { return }
        let activeSrc = source
        for ip in indexPaths.prefix(6) where ip.item < filteredItems.count {
            let item = filteredItems[ip.item]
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
        for ip in indexPaths where ip.item < filteredItems.count {
            let id = filteredItems[ip.item].id
            prefetchTasks[id]?.cancel()
            prefetchTasks.removeValue(forKey: id)
        }
    }
}

// MARK: - UIDocumentPickerDelegate (Change Folder for USB External Storage)

extension MainGalleryViewController: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let folderURL = urls.first else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await self.hub.usbStorageSource.attachFolder(url: folderURL)
                self.selectedIDs.removeAll()
                self.updateItems(items)
                self.showGlassToast("已切换到新目录（\(items.count) 项媒体）")
            } catch {
                DebugLogger.shared.error("USBStorage", "读取目录失败: \(error.localizedDescription)")
                self.showGlassToast("读取目录失败: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Compact Native 2-Line Navigation Title View

@MainActor
private final class GalleryNavTitleView: UIView {
    private let dotView: UIView = {
        let v = UIView()
        v.backgroundColor = .systemGreen
        v.layer.cornerRadius = 3.5
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 7).isActive = true
        v.heightAnchor.constraint(equalToConstant: 7).isActive = true
        return v
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 15, weight: .semibold)
        l.textColor = .label
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    private let spinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.58, y: 0.58)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        return ai
    }()

    private let subtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        l.textColor = .secondaryLabel
        l.lineBreakMode = .byTruncatingTail
        return l
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)

        let topRow = UIStackView(arrangedSubviews: [dotView, titleLabel])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 6

        let bottomRow = UIStackView(arrangedSubviews: [spinner, subtitleLabel])
        bottomRow.axis = .horizontal
        bottomRow.alignment = .center
        bottomRow.spacing = 4

        let stack = UIStackView(arrangedSubviews: [topRow, bottomRow])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, subtitle: String, dotColor: UIColor, isLoading: Bool) {
        titleLabel.text = title
        subtitleLabel.text = subtitle
        dotView.backgroundColor = dotColor
        if isLoading {
            spinner.isHidden = false
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            spinner.isHidden = true
        }
    }
}

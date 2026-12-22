import UIKit
import UniformTypeIdentifiers

/// Minimalist Liquid Glass native UIKit gallery controller uniting Wi-Fi 5GHz,
/// USB Auto (ImageCaptureCore), and USB External Storage under `CameraPhotoSource`.
@MainActor
public final class MainGalleryViewController: UIViewController {
    // MARK: - Sources & Services

    private let wifiSource = WiFiCameraSource()
    private let usbPTPSource = USBPTPCameraSource()
    private let usbStorageSource = ExternalVolumePhotoSource()
    private let transferCoordinator = TransferCoordinator()

    private var activeLink: CameraLinkType = .wifi
    private var activeSource: any CameraPhotoSource {
        switch activeLink {
        case .wifi: return wifiSource
        case .usbPTP: return usbPTPSource
        case .usbStorage: return usbStorageSource
        }
    }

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
    private var catalogLoading: CatalogLoadingProgress = .idle
    private var cachedDiskUsageBytes: Int64 = 0

    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var scrollDemandToken: UUID?
    private var scrollDemandSource: (any CameraPhotoSource)?
    private let haptic = UISelectionFeedbackGenerator()
    private let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - Liquid Glass UI Hierarchy

    private let backdropView = AmbientBackdropView()
    private let topScrim = ScrollEdgeScrimView(edge: .top)
    private let bottomScrim = ScrollEdgeScrimView(edge: .bottom)

    // Pinned top chrome floating over the top scroll-edge mask (no glass-on-glass wrappers).
    private let floatingHeaderStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let linkSegmentControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: CameraLinkType.allCases.map(\.shortLabel))
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let statusGlass = GlassView(style: .regular, shape: .rounded(18), interactive: false)

    private let statusDot: UIView = {
        let v = UIView()
        v.backgroundColor = .systemGray
        v.layer.cornerRadius = 4.5
        v.layer.shadowRadius = 4
        v.layer.shadowOffset = .zero
        v.layer.shadowOpacity = 0.0
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .label
        l.numberOfLines = 2
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let sdSlotControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ["SD1", "SD2"])
        sc.selectedSegmentIndex = 0
        sc.isHidden = true
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let connectButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "连接",
            role: .prominent,
            tint: .systemBlue,
            compact: true
        )
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }()

    private let filterControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: PhotoFilter.allCases.map(\.title))
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        return sc
    }()

    private let quickActionStack: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.spacing = 6
        s.alignment = .center
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let catalogSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        return ai
    }()

    private let countLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        l.textColor = .secondaryLabel
        return l
    }()

    private let selectUnimportedButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "仅选未传",
            role: .standard,
            tint: .systemBlue,
            compact: true
        )
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }()

    private let selectAllButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "全选",
            role: .standard,
            tint: .label,
            compact: true
        )
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }()

    private let clearSelectionButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .secondaryLabel
        var attr = AttributedString("清空")
        attr.font = .systemFont(ofSize: 12.5, weight: .medium)
        cfg.attributedTitle = attr
        let b = UIButton(configuration: cfg)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }()

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let refreshControl = UIRefreshControl()

    private let emptyStateView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let emptyCardGlass = GlassView(style: .regular, shape: .rounded(28), interactive: false)

    private let emptyLoadingSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .large)
        ai.hidesWhenStopped = true
        ai.isHidden = true
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let emptyIconView: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 40, weight: .medium)
        let iv = UIImageView(image: UIImage(systemName: "camera.aperture", withConfiguration: cfg))
        iv.tintColor = .systemBlue
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let emptyTitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 18, weight: .semibold)
        l.textColor = .label
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let emptySubtitleLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .regular)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let emptyCTAButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "连接 Lumix 相机",
            systemImage: "wifi",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let transferBar = TransferBarView()
    private let debugDrawer = DebugLogDrawerView()

    // MARK: - Lifecycle

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "LumixFast"
        view.backgroundColor = .systemBackground

        setupNavigationBar()
        setupCollectionView()
        setupLayout()
        setupBindings()
        wireSources()
        updateEmptyStateCopy()

        Task {
            importedKeys = await ImportHistoryStore.shared.allImportedKeys()
            applyFilterAndReload()
            await refreshDiskCacheUsageAndMenu()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Start the photo grid cleanly below the pinned header, while allowing scrolled photos
        // to slide underneath the frosted ScrollEdgeScrimView masks at top & bottom.
        let topInset = max(0, floatingHeaderStack.frame.maxY - view.safeAreaInsets.top + 10)
        let bottomAnchorY = isTransferBarShown ? transferBar.frame.minY : debugDrawer.frame.minY
        let bottomInset = max(56, view.bounds.height - bottomAnchorY - view.safeAreaInsets.bottom + 14)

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
        rebuildSettingsMenu()
        updateNavRightButtons()
    }

    private func refreshDiskCacheUsageAndMenu() async {
        cachedDiskUsageBytes = await ImageThumbnailCache.shared.currentDiskUsageBytes()
        rebuildSettingsMenu()
    }

    private func rebuildSettingsMenu() {
        let currentAlbum = PhotoLibraryImporter.shared.albumTarget
        let albumActions = ImportAlbumTarget.allCases.map { target in
            UIAction(
                title: target.displayTitle,
                state: (target == currentAlbum) ? .on : .off
            ) { [weak self] _ in
                PhotoLibraryImporter.shared.albumTarget = target
                self?.rebuildSettingsMenu()
                self?.showToast("导入目标相册：\(target.displayTitle)")
            }
        }
        let albumMenu = UIMenu(
            title: "导入目标相册",
            subtitle: currentAlbum.displayTitle,
            image: UIImage(systemName: "photo.on.rectangle.angled"),
            children: albumActions
        )

        let currentCapMB = ImageThumbnailCache.shared.diskLimitMB
        let usedText = ByteCountFormatter.string(fromByteCount: cachedDiskUsageBytes, countStyle: .file)
        let cacheSubtitle = (currentCapMB == 0)
            ? "已关闭（仅内存）"
            : "已用 \(usedText) / 上限 \(currentCapMB) MB"

        var cacheActions: [UIAction] = ImageThumbnailCache.presetDiskLimitsMB.map { mb in
            let label: String
            if mb == 0 {
                label = "关闭本地缓存（仅内存）"
            } else if mb == ImageThumbnailCache.defaultDiskLimitMB {
                label = "\(mb) MB（推荐）"
            } else {
                label = "\(mb) MB"
            }
            return UIAction(
                title: label,
                state: (currentCapMB == mb) ? .on : .off
            ) { [weak self] _ in
                ImageThumbnailCache.shared.setDiskLimitMB(mb)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    await self?.refreshDiskCacheUsageAndMenu()
                }
                self?.showToast(mb == 0 ? "已关闭缩略图本地缓存" : "缩略图本地缓存上限已设为 \(mb) MB")
            }
        }

        let isCustomCap = !ImageThumbnailCache.presetDiskLimitsMB.contains(currentCapMB)
        cacheActions.append(
            UIAction(
                title: isCustomCap ? "自定义容量（当前 \(currentCapMB) MB）..." : "自定义容量 (MB)...",
                image: UIImage(systemName: "slider.horizontal.3"),
                state: isCustomCap ? .on : .off
            ) { [weak self] _ in
                self?.presentCustomCacheLimitAlert()
            }
        )

        let cacheMenu = UIMenu(
            title: "缩略图本地缓存上限",
            subtitle: cacheSubtitle,
            image: UIImage(systemName: "internaldrive"),
            children: cacheActions
        )

        let settingsMenu = UIMenu(title: "设置与工具", children: [
            albumMenu,
            cacheMenu,
            UIAction(title: "设置 Wi-Fi 相机 IP", image: UIImage(systemName: "network")) { [weak self] _ in
                self?.presentIPSettingsAlert()
            },
            UIAction(title: "Lumix 连接指南", image: UIImage(systemName: "questionmark.circle")) { [weak self] _ in
                self?.presentConnectionGuideAlert()
            },
            UIAction(title: "展开/折叠 Debug 日志", image: UIImage(systemName: "terminal")) { [weak self] _ in
                self?.debugDrawer.toggleExpanded()
            },
            UIAction(title: "清空缩略图缓存（内存+本地）", image: UIImage(systemName: "trash")) { [weak self] _ in
                ImageThumbnailCache.shared.clearAll()
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    await self?.refreshDiskCacheUsageAndMenu()
                }
                self?.showToast("已清空全部缩略图缓存")
            },
            UIAction(title: "重置已导入记录", image: UIImage(systemName: "arrow.counterclockwise"), attributes: .destructive) { [weak self] _ in
                Task { [weak self] in
                    await ImportHistoryStore.shared.clearAll()
                    self?.importedKeys = []
                    self?.applyFilterAndReload()
                    self?.showToast("已重置导入记录")
                }
            }
        ])

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: settingsMenu
        )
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
        LiquidGlass.hideSystemTopEdgeEffect(of: collectionView)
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
                source: self.activeSource
            )
            return cell
        }
    }

    private func setupLayout() {
        // Layering:
        // 1. Ambient backdrop & full-bleed photo grid
        // 2. Empty state card (hidden when photos exist)
        // 3. Top & bottom frosted scroll-edge masks so photos never clash with pinned controls
        // 4. Native Liquid Glass controls (header stack, transfer dock, debug drawer)
        view.addSubview(backdropView)
        view.addSubview(collectionView)
        view.addSubview(emptyStateView)
        view.addSubview(topScrim)
        view.addSubview(bottomScrim)
        view.addSubview(floatingHeaderStack)
        view.addSubview(transferBar)
        view.addSubview(debugDrawer)

        let statusRow = UIStackView(arrangedSubviews: [statusDot, statusLabel, sdSlotControl, connectButton])
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 8
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusGlass.contentView.addSubview(statusRow)

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        quickActionStack.addArrangedSubview(catalogSpinner)
        quickActionStack.addArrangedSubview(countLabel)
        quickActionStack.addArrangedSubview(spacer)
        quickActionStack.addArrangedSubview(selectUnimportedButton)
        quickActionStack.addArrangedSubview(selectAllButton)
        quickActionStack.addArrangedSubview(clearSelectionButton)

        floatingHeaderStack.addArrangedSubview(linkSegmentControl)
        floatingHeaderStack.addArrangedSubview(statusGlass)
        floatingHeaderStack.addArrangedSubview(filterControl)
        floatingHeaderStack.addArrangedSubview(quickActionStack)

        let emptyStack = UIStackView(arrangedSubviews: [emptyLoadingSpinner, emptyIconView, emptyTitleLabel, emptySubtitleLabel, emptyCTAButton])
        emptyStack.axis = .vertical
        emptyStack.alignment = .center
        emptyStack.spacing = 12
        emptyStack.setCustomSpacing(22, after: emptySubtitleLabel)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyCardGlass.contentView.addSubview(emptyStack)
        emptyStateView.addSubview(emptyCardGlass)

        transferBar.isHidden = true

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

            bottomScrim.topAnchor.constraint(equalTo: debugDrawer.topAnchor, constant: -36),
            bottomScrim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomScrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomScrim.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            floatingHeaderStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            floatingHeaderStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            floatingHeaderStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),

            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),

            sdSlotControl.widthAnchor.constraint(equalToConstant: 82),
            sdSlotControl.heightAnchor.constraint(equalToConstant: 26),

            statusRow.topAnchor.constraint(equalTo: statusGlass.contentView.topAnchor, constant: 9),
            statusRow.leadingAnchor.constraint(equalTo: statusGlass.contentView.leadingAnchor, constant: 12),
            statusRow.trailingAnchor.constraint(equalTo: statusGlass.contentView.trailingAnchor, constant: -10),
            statusRow.bottomAnchor.constraint(equalTo: statusGlass.contentView.bottomAnchor, constant: -9),

            quickActionStack.heightAnchor.constraint(equalToConstant: 30),

            emptyStateView.topAnchor.constraint(equalTo: floatingHeaderStack.bottomAnchor, constant: 12),
            emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            emptyStateView.bottomAnchor.constraint(equalTo: debugDrawer.topAnchor, constant: -16),

            emptyCardGlass.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyCardGlass.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -8),
            emptyCardGlass.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor),
            emptyCardGlass.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor),
            emptyCardGlass.widthAnchor.constraint(lessThanOrEqualToConstant: 360),

            emptyStack.topAnchor.constraint(equalTo: emptyCardGlass.contentView.topAnchor, constant: 28),
            emptyStack.leadingAnchor.constraint(equalTo: emptyCardGlass.contentView.leadingAnchor, constant: 24),
            emptyStack.trailingAnchor.constraint(equalTo: emptyCardGlass.contentView.trailingAnchor, constant: -24),
            emptyStack.bottomAnchor.constraint(equalTo: emptyCardGlass.contentView.bottomAnchor, constant: -26),
            emptyCTAButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),

            debugDrawer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            debugDrawer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            debugDrawer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),

            transferBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            transferBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            transferBar.bottomAnchor.constraint(equalTo: debugDrawer.topAnchor, constant: -10)
        ])
    }

    private func setupBindings() {
        linkSegmentControl.addTarget(self, action: #selector(didChangeLinkMode), for: .valueChanged)
        connectButton.addTarget(self, action: #selector(didTapPrimaryConnect), for: .touchUpInside)
        emptyCTAButton.addTarget(self, action: #selector(didTapPrimaryConnect), for: .touchUpInside)
        sdSlotControl.addTarget(self, action: #selector(didChangeSDSlot), for: .valueChanged)
        filterControl.addTarget(self, action: #selector(didChangeFilter), for: .valueChanged)
        selectUnimportedButton.addTarget(self, action: #selector(didTapSelectUnimported), for: .touchUpInside)
        selectAllButton.addTarget(self, action: #selector(didTapSelectAll), for: .touchUpInside)
        clearSelectionButton.addTarget(self, action: #selector(didTapClearSelection), for: .touchUpInside)

        transferBar.onImportTapped = { [weak self] in
            self?.startBatchImport()
        }
        transferBar.onCancelTapped = { [weak self] in
            Task { [weak self] in
                await self?.transferCoordinator.cancelCurrentBatch()
            }
        }
        transferBar.onFormatPreferenceChanged = { [weak self] pref in
            self?.importPreference = pref
            self?.refreshTransferBar()
        }
    }

    private func wireSources() {
        let allSources: [any CameraPhotoSource] = [wifiSource, usbPTPSource, usbStorageSource]
        for source in allSources {
            let link = source.linkType
            source.onStateChange = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.activeLink == link else { return }
                    self.renderConnectionState(state)
                }
            }
            source.onItemsUpdated = { [weak self] items in
                Task { @MainActor [weak self] in
                    guard let self, self.activeLink == link else { return }
                    self.updateItems(items)
                }
            }
            source.onLoadingProgress = { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.activeLink == link else { return }
                    self.updateCatalogLoading(progress)
                }
            }
        }
        renderConnectionState(.disconnected(reason: "点击“连接”加入 Lumix 相机 5GHz 热点 (\(wifiSource.configuredHost))"))
    }

    // MARK: - Actions

    @objc private func didChangeLinkMode() {
        guard !isTransferring else {
            linkSegmentControl.selectedSegmentIndex = CameraLinkType.allCases.firstIndex(of: activeLink) ?? 0
            showToast("正在传输中，请先等待完成或取消")
            return
        }
        let idx = linkSegmentControl.selectedSegmentIndex
        guard idx >= 0, idx < CameraLinkType.allCases.count else { return }
        let next = CameraLinkType.allCases[idx]
        guard next != activeLink else { return }

        endScrollDemand()
        cancelAllPrefetches()
        activeLink = next
        selectedIDs.removeAll()
        isSelectionMode = false
        catalogLoading = .idle
        updateNavRightButtons()
        allItems = []
        applyFilterAndReload()
        updateEmptyStateCopy()

        Task {
            let state = await activeSource.currentState
            renderConnectionState(state)
            if state.isConnected {
                if activeLink == .wifi, !wifiSource.cachedCatalogItems.isEmpty {
                    updateItems(wifiSource.cachedCatalogItems)
                } else {
                    _ = try? await activeSource.refreshPhotoList()
                }
            }
        }
    }

    @objc private func didTapPrimaryConnect() {
        if activeLink == .usbStorage {
            presentFolderPicker()
            return
        }

        switch latestState {
        case .discovering, .connecting, .reconnecting, .awaitingCameraApproval:
            return
        case .connected:
            Task {
                await activeSource.disconnect()
                allItems = []
                selectedIDs.removeAll()
                applyFilterAndReload()
            }
            return
        case .disconnected, .error:
            break
        }

        Task {
            connectButton.isEnabled = false
            emptyCTAButton.isEnabled = false
            updateCatalogLoading(
                CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: "正在连接并读取相机照片...")
            )
            defer {
                connectButton.isEnabled = true
                emptyCTAButton.isEnabled = true
            }
            do {
                try await activeSource.connect()
                _ = try await activeSource.refreshPhotoList()
                await refreshDiskCacheUsageAndMenu()
            } catch {
                updateCatalogLoading(.idle)
                DebugLogger.shared.error("UI", "连接流程失败: \(error.localizedDescription)")
                showToast(error.localizedDescription)
            }
        }
    }

    @objc private func didChangeSDSlot() {
        guard activeLink == .wifi || activeLink == .usbPTP else { return }
        let slot: SDSlot = (sdSlotControl.selectedSegmentIndex == 0) ? .sd1 : .sd2
        sdSlotControl.isEnabled = false
        let source = activeSource

        Task {
            defer { sdSlotControl.isEnabled = true }
            updateCatalogLoading(
                CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: "正在切换到 \(slot.displayName)...")
            )
            do {
                try await source.switchSDSlot(slot)
                selectedIDs.removeAll()
                _ = try await source.refreshPhotoList()
                showToast("已切换到 \(slot.displayName)")
            } catch {
                updateCatalogLoading(.idle)
                showToast("切卡槽失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func didChangeFilter() {
        if let filter = PhotoFilter(rawValue: filterControl.selectedSegmentIndex) {
            activeFilter = filter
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
        refreshTransferBar()
    }

    @objc private func didTapSelectUnimported() {
        let targets = filteredItems.filter { !importedKeys.contains($0.dedupKey) }
        guard !targets.isEmpty else {
            showToast("当前筛选下没有未导入的照片")
            return
        }
        isSelectionMode = true
        updateNavRightButtons()
        selectedIDs = Set(targets.map(\.id))
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    @objc private func didTapSelectAll() {
        guard !filteredItems.isEmpty else { return }
        isSelectionMode = true
        updateNavRightButtons()
        selectedIDs = Set(filteredItems.map(\.id))
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    @objc private func didTapClearSelection() {
        selectedIDs.removeAll()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    @objc private func didTapRefresh() {
        guard latestState.isConnected else {
            didTapPrimaryConnect()
            return
        }
        Task {
            do {
                _ = try await activeSource.refreshPhotoList()
                await refreshDiskCacheUsageAndMenu()
            } catch {
                updateCatalogLoading(.idle)
                showToast("刷新失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func didPullRefresh() {
        Task {
            defer { refreshControl.endRefreshing() }
            guard latestState.isConnected else { return }
            do {
                _ = try await activeSource.refreshPhotoList()
                await refreshDiskCacheUsageAndMenu()
            } catch {
                updateCatalogLoading(.idle)
                showToast("刷新失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let pt = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: pt),
              indexPath.item < filteredItems.count else { return }
        let item = filteredItems[indexPath.item]
        if !isSelectionMode {
            isSelectionMode = true
            updateNavRightButtons()
        }
        selectedIDs.insert(item.id)
        haptic.selectionChanged()
        reconfigureVisibleCells()
        refreshTransferBar()
    }

    // MARK: - USB External Storage Folder Picker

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
        let source = activeSource

        Task { [weak self] in
            guard let self else { return }
            let result = await self.transferCoordinator.importBatch(
                items: chosen,
                from: source,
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
                self.showToast("已取消传输（已导入 \(result.succeeded) 张）")
            } else if result.failed == 0 {
                self.notificationHaptic.notificationOccurred(.success)
                self.showToast(String(format: "成功导入 %d 张 · 平均 %.1f MB/s", result.succeeded, avgMBs))
            } else {
                self.notificationHaptic.notificationOccurred(.warning)
                self.showToast("导入完成: 成功 \(result.succeeded) / 失败 \(result.failed)（详见 Debug 日志）")
            }
        }
    }

    private func importSingleItem(_ item: CameraPhotoItem, preference: ImportFormatPreference) async -> Bool {
        let source = activeSource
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
            notificationHaptic.notificationOccurred(.success)
            return true
        } catch {
            DebugLogger.shared.error("Import", "单张导入失败 \(item.primaryFilename): \(error.localizedDescription)")
            showToast("导入失败: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Rendering Helpers

    private func renderConnectionState(_ state: CameraConnectionState) {
        latestState = state
        statusLabel.text = state.statusSummary

        switch state {
        case .connected(let status):
            setStatusDotColor(.systemGreen, glowing: true)
            let isVol = (activeLink == .usbStorage)
            LiquidGlass.configure(
                connectButton,
                title: isVol ? "换目录" : "断开",
                role: isVol ? .prominent : .standard,
                tint: isVol ? .systemBlue : .label,
                compact: true
            )
            if (activeLink == .wifi || activeLink == .usbPTP), (status.sd1Inserted || status.sd2Inserted) {
                sdSlotControl.isHidden = !(status.sd1Inserted && status.sd2Inserted)
                if let cur = status.currentSlot {
                    sdSlotControl.selectedSegmentIndex = (cur == .sd1) ? 0 : 1
                }
            } else {
                sdSlotControl.isHidden = true
            }
        case .discovering, .connecting, .reconnecting:
            setStatusDotColor(.systemOrange, glowing: true)
            LiquidGlass.configure(connectButton, title: "连接中", role: .prominent, tint: .systemOrange, compact: true)
            sdSlotControl.isHidden = true
        case .awaitingCameraApproval:
            setStatusDotColor(.systemYellow, glowing: true)
            LiquidGlass.configure(connectButton, title: "等待确认", role: .prominent, tint: .systemOrange, compact: true)
            sdSlotControl.isHidden = true
        case .error:
            setStatusDotColor(.systemRed, glowing: true)
            LiquidGlass.configure(connectButton, title: "重试", role: .prominent, tint: .systemBlue, compact: true)
            sdSlotControl.isHidden = true
        case .disconnected:
            setStatusDotColor(.systemGray, glowing: false)
            LiquidGlass.configure(
                connectButton,
                title: activeLink == .usbStorage ? "选目录" : "连接",
                role: .prominent,
                tint: .systemBlue,
                compact: true
            )
            sdSlotControl.isHidden = true
        }
    }

    private func setStatusDotColor(_ color: UIColor, glowing: Bool) {
        statusDot.backgroundColor = color
        statusDot.layer.shadowColor = color.cgColor
        statusDot.layer.shadowOpacity = glowing ? 0.65 : 0.0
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
        renderCountAndLoadingIndicator()
        if filteredItems.isEmpty {
            updateEmptyStateCopy()
        }
    }

    private func renderCountAndLoadingIndicator() {
        let unimportedCount = filteredItems.filter { !importedKeys.contains($0.dedupKey) }.count
        if catalogLoading.isLoading {
            catalogSpinner.isHidden = false
            catalogSpinner.startAnimating()
            if filteredItems.isEmpty {
                countLabel.text = catalogLoading.message ?? "正在加载照片..."
            } else if let total = catalogLoading.totalCount, total > 0 {
                countLabel.text = "加载中 \(allItems.count)/\(total) · 未传 \(unimportedCount)"
            } else {
                countLabel.text = "加载中 \(allItems.count) 张 · 未传 \(unimportedCount)"
            }
            countLabel.textColor = .systemBlue
        } else {
            catalogSpinner.stopAnimating()
            catalogSpinner.isHidden = true
            countLabel.text = "共 \(filteredItems.count) 张 · 未传 \(unimportedCount)"
            countLabel.textColor = .secondaryLabel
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

        renderCountAndLoadingIndicator()
        emptyStateView.isHidden = !filteredItems.isEmpty
        if filteredItems.isEmpty {
            updateEmptyStateCopy()
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(filteredItems.map(\.id), toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshTransferBar()
    }

    private func updateEmptyStateCopy() {
        if catalogLoading.isLoading {
            emptyIconView.isHidden = true
            emptyLoadingSpinner.isHidden = false
            emptyLoadingSpinner.startAnimating()
            emptyTitleLabel.text = catalogLoading.message ?? "正在拉取相机照片..."
            if let total = catalogLoading.totalCount, total > 0 {
                emptySubtitleLabel.text = "共检测到 \(total) 张照片，正在优先加载首屏最新照片，请稍候..."
            } else {
                emptySubtitleLabel.text = latestState.statusSummary
            }
            emptyCTAButton.isHidden = true
            return
        }

        emptyLoadingSpinner.stopAnimating()
        emptyLoadingSpinner.isHidden = true
        emptyIconView.isHidden = false
        emptyCTAButton.isHidden = false

        let symCfg = UIImage.SymbolConfiguration(pointSize: 40, weight: .medium)
        switch activeLink {
        case .wifi:
            emptyIconView.image = UIImage(systemName: "wifi", withConfiguration: symCfg)
            emptyTitleLabel.text = "Wi-Fi 5GHz 极速直连"
            emptySubtitleLabel.text = "1. 在 Lumix 相机开启 Wi-Fi（建议 5GHz 频段）\n2. 在 iPhone 系统设置中连上相机热点\n3. 点击下方按钮连接（默认 \(wifiSource.configuredHost)）"
            LiquidGlass.configure(
                emptyCTAButton,
                title: latestState.isConnected ? "刷新相机照片" : "连接 Lumix 相机",
                systemImage: "wifi",
                role: .prominent,
                tint: .systemBlue
            )
        case .usbPTP:
            emptyIconView.image = UIImage(systemName: "cable.connector", withConfiguration: symCfg)
            emptyTitleLabel.text = "USB-C 自动发现 (相机 / 读卡器)"
            emptySubtitleLabel.text = "推荐：相机设「USB 模式 = PC(Storage)」且「USB 供电 = 关(OFF)」，用 USB 3.0/10Gbps 线直连；或直接插 USB-C SD 读卡器。\n若未自动识别，请切右侧「USB 选目录」极速直读。"
            LiquidGlass.configure(
                emptyCTAButton,
                title: "扫描 USB 设备",
                systemImage: "cable.connector",
                role: .prominent,
                tint: .systemBlue
            )
        case .usbStorage:
            emptyIconView.image = UIImage(systemName: "externaldrive.connected.to.line.below", withConfiguration: symCfg)
            emptyTitleLabel.text = "USB-C 外置存储极速直读"
            emptySubtitleLabel.text = "支持 USB-C UHS-II 读卡器（实测 150–260 MB/s，双卡自由切换）或 Lumix 相机 PC(Storage) 挂载卷。\n点击下方按钮选择 LUMIX / SD 卡卷或 DCIM 目录即可秒传，绝不修改原卡文件。"
            LiquidGlass.configure(
                emptyCTAButton,
                title: "选择 SD 卡 / LUMIX 目录",
                systemImage: "folder.fill",
                role: .prominent,
                tint: .systemBlue
            )
        }
    }

    private func refreshTransferBar() {
        let hasSelection = !selectedIDs.isEmpty
        clearSelectionButton.isEnabled = hasSelection
        clearSelectionButton.alpha = hasSelection ? 1.0 : 0.4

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
            withDuration: 0.38,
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
        let source = activeSource
        scrollDemandSource = source
        scrollDemandToken = source.beginDemand(.scrolling)
        cancelAllPrefetches()
    }

    private func endScrollDemand() {
        if let token = scrollDemandToken, let source = scrollDemandSource {
            source.endDemand(token)
        }
        scrollDemandToken = nil
        scrollDemandSource = nil
    }

    // MARK: - Alerts & Liquid Glass Toast

    private func presentCustomCacheLimitAlert() {
        let currentMB = ImageThumbnailCache.shared.diskLimitMB
        let alert = UIAlertController(
            title: "自定义缩略图本地缓存上限",
            message: "仅缓存用于列表快速显示的小尺寸缩略图（不含预览大图与原图）。输入 0 表示关闭本地缓存，范围 0 ~ 4096 MB。",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.text = "\(currentMB)"
            tf.placeholder = "例如 150"
            tf.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let raw = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let mb = Int(raw), mb >= 0 else {
                self?.showToast("请输入有效的数字（MB）")
                return
            }
            let clamped = min(4096, mb)
            ImageThumbnailCache.shared.setDiskLimitMB(clamped)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                await self?.refreshDiskCacheUsageAndMenu()
            }
            self?.showToast(clamped == 0 ? "已关闭缩略图本地缓存" : "缩略图本地缓存上限已设为 \(clamped) MB")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentIPSettingsAlert() {
        let alert = UIAlertController(
            title: "设置相机 Wi-Fi IP",
            message: "Lumix 相机机内热点默认 IP 为 192.168.54.1；若通过路由器连接可填写局域网 IP。",
            preferredStyle: .alert
        )
        alert.addTextField { [weak self] tf in
            tf.text = self?.wifiSource.configuredHost
            tf.placeholder = "192.168.54.1"
            tf.keyboardType = .decimalPad
        }
        alert.addAction(UIAlertAction(title: "恢复默认", style: .default) { [weak self] _ in
            self?.wifiSource.configuredHost = LumixSSDPDiscovery.defaultHotspotIP
            self?.showToast("已恢复默认 IP: 192.168.54.1")
        })
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text ?? ""
            self?.wifiSource.configuredHost = text
            self?.showToast("已保存相机 IP: \(self?.wifiSource.configuredHost ?? "")")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func presentConnectionGuideAlert() {
        let msg = """
        【Wi-Fi 5GHz 链路】
        • 相机菜单 → Wi-Fi → Wi-Fi 功能 → 5GHz 热点；iPhone 连上热点后点“连接”，首次在机身屏幕点“是”。
        • 支持双卡槽 SD1/SD2 实时切换、RAW+JPG 配对导入与 1 Hz 心跳自动重连。

        【USB-C 有线链路（推荐极速）】
        • 相机菜单 → 设置 → IN/OUT → USB：
          1. USB 供电 = 关 (OFF)（防止 4.5W 供电冲突掉线！）
          2. USB 模式 = PC(Storage)（勿选 PC(Tether)）
        • 用 USB 3.0/10Gbps 数据线直连，点「USB 自动」或「USB 选目录」选 LUMIX 卷。
        • 追求 200+ MB/s 极速与双卡自由切换：强烈推荐 USB-C UHS-II SD 读卡器！
        """
        let alert = UIAlertController(title: "Lumix 相机连接指南", message: msg, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default))
        present(alert, animated: true)
    }

    private func showToast(_ message: String) {
        let toastGlass = GlassView(style: .regular, shape: .capsule)
        toastGlass.isUserInteractionEnabled = false
        toastGlass.alpha = 0
        toastGlass.transform = CGAffineTransform(translationX: 0, y: -10).scaledBy(x: 0.94, y: 0.94)

        let label = UILabel()
        label.text = message
        label.font = .systemFont(ofSize: 13.5, weight: .semibold)
        label.textColor = .label
        label.numberOfLines = 2
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        toastGlass.contentView.addSubview(label)

        view.addSubview(toastGlass)
        NSLayoutConstraint.activate([
            toastGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastGlass.topAnchor.constraint(equalTo: floatingHeaderStack.bottomAnchor, constant: 10),
            toastGlass.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            toastGlass.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),

            label.topAnchor.constraint(equalTo: toastGlass.contentView.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: toastGlass.contentView.bottomAnchor, constant: -9),
            label.leadingAnchor.constraint(equalTo: toastGlass.contentView.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: toastGlass.contentView.trailingAnchor, constant: -16)
        ])

        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.5) {
            toastGlass.alpha = 1
            toastGlass.transform = .identity
        } completion: { _ in
            UIView.animate(withDuration: 0.25, delay: 2.2) {
                toastGlass.alpha = 0
                toastGlass.transform = CGAffineTransform(translationX: 0, y: -6).scaledBy(x: 0.96, y: 0.96)
            } completion: { _ in
                toastGlass.removeFromSuperview()
            }
        }
    }
}

// MARK: - UICollectionViewDelegate, UIScrollViewDelegate & Prefetching

extension MainGalleryViewController: UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        // Immediately cancel scrolled-off cell downloads so camera bandwidth focuses 100% on visible cells!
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
        } else {
            // Give full-screen preview 100% exclusive priority on camera Wi-Fi / USB bus!
            endScrollDemand()
            cancelAllPrefetches()
            let previewSource = activeSource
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
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        // Never prefetch off-screen thumbnails while batch transferring or actively flinging!
        guard !isTransferring, scrollDemandToken == nil else { return }
        let source = activeSource
        // Keep prefetch strictly low-priority (max 6 ahead); PriorityDemandController guarantees visible cells always run first!
        for ip in indexPaths.prefix(6) where ip.item < filteredItems.count {
            let item = filteredItems[ip.item]
            let cacheKey = "tn-\(item.dedupKey)"
            if ImageThumbnailCache.shared.memoryImage(forKey: cacheKey) != nil { continue }
            if prefetchTasks[item.id] != nil { continue }

            let dedupKey = item.dedupKey
            let task = Task(priority: .background) { [weak self] in
                if await ImageThumbnailCache.shared.loadDiskListThumbnail(forDedupKey: dedupKey, memoryKey: cacheKey) == nil,
                   !Task.isCancelled,
                   let img = try? await source.loadThumbnailImage(for: item, highPriority: false),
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

// MARK: - UIDocumentPickerDelegate

extension MainGalleryViewController: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let folderURL = urls.first else { return }
        Task {
            do {
                let items = try await usbStorageSource.attachFolder(url: folderURL)
                updateItems(items)
                showToast("已读取 \(items.count) 项媒体")
                await refreshDiskCacheUsageAndMenu()
            } catch {
                DebugLogger.shared.error("USBStorage", "读取目录失败: \(error.localizedDescription)")
                showToast("读取目录失败: \(error.localizedDescription)")
            }
        }
    }
}

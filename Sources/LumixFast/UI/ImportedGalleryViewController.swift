import Photos
import UIKit

/// Native iOS Photos-style **相册** tab displaying imported camera photos grouped by shooting date,
/// with top-right `RAW` / `RAW+JPG` badges, full-screen EXIF preview, and native Navigation Bar
/// popup menus for source scope and format filtering (zero stacked top segmented bars).
@MainActor
public final class ImportedGalleryViewController: UIViewController {
    private struct DateSection: Hashable {
        let key: String
        let title: String
        let items: [ImportedPhotoItem]
    }

    /// Invoked when the user taps "去传输页导入" from the empty state.
    public var onRequestSwitchToTransferTab: (() -> Void)?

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

    // MARK: - Native UI Hierarchy

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private let refreshControl = UIRefreshControl()

    // Clean native empty / permission state view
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

    // Floating Liquid Glass batch selection action dock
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

    private func makeSameYearDateFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMd", options: 0, locale: L10n.locale)
        return f
    }

    private func makeOtherYearDateFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateFormat = DateFormatter.dateFormat(fromTemplate: "yMMMd", options: 0, locale: L10n.locale)
        return f
    }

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
        let bottomInset: CGFloat = isActionBarShown ? 84 : 16
        if abs(collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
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
        // Left bar item: Source Scope pull-down Popup Menu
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

        // Right bar items: Select/Done + Native Format Filter Popup Menu
        let selectBtn = UIBarButtonItem(
            title: isSelectionMode ? L10n.tr("common.done") : L10n.tr("common.select"),
            style: isSelectionMode ? .done : .plain,
            target: self,
            action: #selector(didTapToggleSelectionMode)
        )

        let filterActions = ImportedPhotoFilter.allCases.map { filter in
            UIAction(
                title: filter.title,
                state: (filter == activeFilter) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeFilter != filter else { return }
                self.activeFilter = filter
                self.applyFilterAndReload()
                self.rebuildNavigationMenus()
            }
        }
        let filterSection = UIMenu(title: L10n.tr("filter.menu_title"), options: .displayInline, children: filterActions)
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
            menu: UIMenu(children: [filterSection, refreshSection])
        )
        filterBtn.tintColor = isFiltered ? .systemBlue : nil

        navigationItem.rightBarButtonItems = [selectBtn, filterBtn]
    }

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
            section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 3, bottom: 16, trailing: 3)

            let headerSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .absolute(32)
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
            let subtitleSuffix = (indexPath.section == 0 && self.activeFilter != .all)
                ? " · \(L10n.tr("filter.prefix", self.activeFilter.title))"
                : ""
            header.configure(title: section.title + subtitleSuffix, count: section.items.count)
            return header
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
            selectionActionGlass.heightAnchor.constraint(equalToConstant: 56),

            actionRow.leadingAnchor.constraint(equalTo: selectionActionGlass.contentView.leadingAnchor, constant: 18),
            actionRow.trailingAnchor.constraint(equalTo: selectionActionGlass.contentView.trailingAnchor, constant: -12),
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
        let sameYearFormatter = makeSameYearDateFormatter()
        let otherYearFormatter = makeOtherYearDateFormatter()

        var orderedKeys: [String] = []
        var grouped: [String: [ImportedPhotoItem]] = [:]
        var titles: [String: String] = [:]

        for item in items {
            let date = item.creationDate
            let key: String
            let title: String
            if date == .distantPast {
                key = "unknown"
                title = L10n.tr("albums.date.unknown")
            } else {
                key = Self.dayKeyFormatter.string(from: date)
                if calendar.isDateInToday(date) {
                    title = L10n.tr("albums.date.today")
                } else if calendar.isDateInYesterday(date) {
                    title = L10n.tr("albums.date.yesterday")
                } else if calendar.component(.year, from: date) == currentYear {
                    title = sameYearFormatter.string(from: date)
                } else {
                    title = otherYearFormatter.string(from: date)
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
        let symCfg = UIImage.SymbolConfiguration(pointSize: 42, weight: .regular)

        if authStatus == .notDetermined {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "photo.badge.checkmark", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.auth_prompt.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.auth_prompt.subtitle")
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.auth_prompt.button"), systemImage: "checkmark.shield.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
            return
        }

        if authStatus == .denied || authStatus == .restricted {
            emptyStateView.isHidden = false
            emptyIconView.image = UIImage(systemName: "lock.rectangle.stack", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.auth_denied.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.auth_denied.subtitle")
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
            emptyTitleLabel.text = L10n.tr("albums.empty.filtered.title", activeFilter.title)
            emptySubtitleLabel.text = L10n.tr("albums.empty.filtered.subtitle", activeScope.title, allItems.count)
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.filtered.button"), systemImage: "photo.stack", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = true
        } else {
            emptyIconView.image = UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: symCfg)
            emptyTitleLabel.text = L10n.tr("albums.empty.no_photos.title")
            emptySubtitleLabel.text = L10n.tr("albums.empty.no_photos.subtitle")
            LiquidGlass.configure(emptyPrimaryButton, title: L10n.tr("albums.empty.no_photos.primary_button"), systemImage: "arrow.down.circle.fill", role: .prominent, tint: .systemBlue)
            emptySecondaryButton.isHidden = (activeScope == .systemAllPhotos)
        }
    }

    private func refreshSelectionActionBar() {
        let shouldShow = isSelectionMode && !selectedIDs.isEmpty
        selectionCountLabel.text = L10n.tr("albums.selection.count", selectedIDs.count)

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
        let side = ((width - 6 - (columns - 1) * 3) / columns) * scale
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

    @objc private func didTapToggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedIDs.removeAll()
        }
        rebuildNavigationMenus()
        reconfigureVisibleCells()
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
                self.rebuildNavigationMenus()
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

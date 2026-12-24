import UIKit

/// Full-screen, color-coded Debug Log viewer pushed from **设置 → Debug 日志**.
///
/// Follows iOS HIG with zero top segmented bars: log level filtering and copy/share/clear
/// tools all live inside native Navigation Bar pull-down `UIMenu` popups.
@MainActor
public final class DebugLogViewController: UIViewController {
    private enum LevelFilter: Int, CaseIterable {
        case all = 0
        case warnAndAbove = 1
        case errorOnly = 2

        var title: String {
            switch self {
            case .all: return L10n.tr("debug_log.filter.all")
            case .warnAndAbove: return L10n.tr("debug_log.filter.warn")
            case .errorOnly: return L10n.tr("debug_log.filter.error")
            }
        }

        var minLevel: DebugLogLevel? {
            switch self {
            case .all: return nil
            case .warnAndAbove: return .warn
            case .errorOnly: return .error
            }
        }
    }

    private var activeFilter: LevelFilter = .all
    private var autoScrollToBottom = true
    private nonisolated(unsafe) var logObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var pendingReloadTask: Task<Void, Never>?

    private let textView: UITextView = {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .systemBackground
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 20, right: 12)
        tv.translatesAutoresizingMaskIntoConstraints = false
        return tv
    }()

    deinit {
        pendingReloadTask?.cancel()
        if let logObserver {
            NotificationCenter.default.removeObserver(logObserver)
        }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.tr("debug_log.title")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground

        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        rebuildNavigationMenus()
        reloadLogs()

        logObserver = NotificationCenter.default.addObserver(
            forName: DebugLogger.didAppendNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReload()
            }
        }
    }

    private func scheduleReload() {
        guard pendingReloadTask == nil else { return }
        pendingReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self else { return }
            self.pendingReloadTask = nil
            self.reloadLogs()
        }
    }

    private func rebuildNavigationMenus() {
        let filterActions = LevelFilter.allCases.map { filter in
            UIAction(
                title: filter.title,
                state: (filter == activeFilter) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.activeFilter != filter else { return }
                self.activeFilter = filter
                self.rebuildNavigationMenus()
                self.reloadLogs()
            }
        }
        let isFiltered = (activeFilter != .all)
        let filterIcon = isFiltered
            ? "line.3.horizontal.decrease.circle.fill"
            : "line.3.horizontal.decrease.circle"
        let filterBtn = UIBarButtonItem(
            image: UIImage(systemName: filterIcon),
            menu: UIMenu(title: L10n.tr("debug_log.filter.menu_title"), children: filterActions)
        )
        filterBtn.tintColor = isFiltered ? .systemBlue : nil

        let copyAction = UIAction(title: L10n.tr("debug_log.action.copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            guard let self else { return }
            UIPasteboard.general.string = DebugLogger.shared.exportText(minLevel: self.activeFilter.minLevel)
            self.showGlassToast(L10n.tr("debug_log.toast.copied"))
        }
        let shareAction = UIAction(title: L10n.tr("debug_log.action.share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            self?.shareCurrentLogs()
        }
        let autoScrollAction = UIAction(
            title: L10n.tr("debug_log.action.auto_scroll"),
            image: UIImage(systemName: "arrow.down.to.line"),
            state: autoScrollToBottom ? .on : .off
        ) { [weak self] _ in
            guard let self else { return }
            self.autoScrollToBottom.toggle()
            self.rebuildNavigationMenus()
        }
        let clearAction = UIAction(
            title: L10n.tr("debug_log.action.clear"),
            image: UIImage(systemName: "trash"),
            attributes: .destructive
        ) { [weak self] _ in
            DebugLogger.shared.clear()
            self?.reloadLogs()
            self?.showGlassToast(L10n.tr("debug_log.toast.cleared"))
        }

        let actionsMenu = UIMenu(children: [
            UIMenu(title: "", options: .displayInline, children: [copyAction, shareAction, autoScrollAction]),
            UIMenu(title: "", options: .displayInline, children: [clearAction])
        ])
        let moreBtn = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: actionsMenu
        )

        navigationItem.rightBarButtonItems = [moreBtn, filterBtn]
    }

    private func reloadLogs() {
        let entries = DebugLogger.shared.allEntries()
        let filtered: [DebugLogEntry]
        switch activeFilter {
        case .all:
            filtered = entries
        case .warnAndAbove:
            filtered = entries.filter { $0.level == .warn || $0.level == .error }
        case .errorOnly:
            filtered = entries.filter { $0.level == .error }
        }

        let font = UIFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        if filtered.isEmpty {
            textView.attributedText = NSAttributedString(
                string: L10n.tr("debug_log.empty"),
                attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel]
            )
            return
        }

        let result = NSMutableAttributedString()
        for (idx, entry) in filtered.enumerated() {
            let line = DebugLogger.shared.formatEntry(entry) + (idx + 1 < filtered.count ? "\n" : "")
            let color: UIColor
            switch entry.level {
            case .debug: color = .secondaryLabel
            case .info: color = .label
            case .warn: color = .systemOrange
            case .error: color = .systemRed
            }
            result.append(NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: color]))
        }

        textView.attributedText = result
        if autoScrollToBottom {
            let len = textView.text.utf16.count
            if len > 0 {
                textView.scrollRangeToVisible(NSRange(location: max(0, len - 1), length: 1))
            }
        }
    }

    private func shareCurrentLogs() {
        let text = DebugLogger.shared.exportText(minLevel: activeFilter.minLevel)
        let content = text.isEmpty ? L10n.tr("debug_log.share_empty") : text
        let sheet = UIActivityViewController(activityItems: [content], applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.first
        present(sheet, animated: true)
    }
}

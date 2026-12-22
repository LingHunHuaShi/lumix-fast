import UIKit

/// Collapsible adaptive Liquid Glass in-app Debug Log drawer for on-device Wi-Fi & USB troubleshooting.
@MainActor
public final class DebugLogDrawerView: UIView {
    private var isExpanded = false
    private var heightConstraint: NSLayoutConstraint?
    private var selectedFilterIndex = 0 // 0 = All, 1 = Warn+, 2 = Error

    private let glassView = GlassView(style: .regular, shape: .capsule, interactive: true)

    private let headerView: UIView = {
        let v = UIView()
        v.backgroundColor = .clear
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let separatorView: UIView = {
        let v = UIView()
        v.backgroundColor = .separator
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let toggleButton: UIButton = {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = .label
        cfg.imagePadding = 6
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 6)
        let btn = UIButton(configuration: cfg)
        btn.contentHorizontalAlignment = .left
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }()

    private let filterControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ["ALL", "WRN", "ERR"])
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        sc.isHidden = true
        return sc
    }()

    private let copyButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("复制", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        btn.setTitleColor(.systemBlue, for: .normal)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isHidden = true
        return btn
    }()

    private let clearButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("清空", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        btn.setTitleColor(.systemRed, for: .normal)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isHidden = true
        return btn
    }()

    private let textView: UITextView = {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.35)
        tv.textColor = .label
        tv.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        tv.layer.cornerRadius = 12
        tv.layer.cornerCurve = .continuous
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 10, bottom: 10, right: 10)
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.isHidden = true
        return tv
    }()

    nonisolated(unsafe) private var observerToken: (any NSObjectProtocol)?
    nonisolated(unsafe) private var pendingReloadTask: Task<Void, Never>?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setupLayout()
        setupActions()
        updateHeaderTitle()
        reloadLogs()

        observerToken = NotificationCenter.default.addObserver(
            forName: DebugLogger.didAppendNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReloadLogs()
            }
        }
    }

    private func scheduleReloadLogs() {
        guard pendingReloadTask == nil else { return }
        pendingReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            self.pendingReloadTask = nil
            self.reloadLogs()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        pendingReloadTask?.cancel()
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    public func toggleExpanded() {
        setExpanded(!isExpanded, animated: true)
    }

    public func setExpanded(_ expanded: Bool, animated: Bool) {
        isExpanded = expanded
        heightConstraint?.constant = expanded ? 268 : 38
        glassView.shape = expanded ? .rounded(22) : .capsule
        separatorView.isHidden = !expanded
        filterControl.isHidden = !expanded
        copyButton.isHidden = !expanded
        clearButton.isHidden = !expanded
        textView.isHidden = !expanded
        updateHeaderTitle()

        let changes: () -> Void = {
            self.superview?.layoutIfNeeded()
        }
        if animated {
            UIView.animate(
                withDuration: 0.34,
                delay: 0,
                usingSpringWithDamping: 0.84,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction],
                animations: changes
            )
        } else {
            changes()
        }
        if expanded {
            reloadLogs()
        }
    }

    private func setupLayout() {
        addSubview(glassView)
        glassView.contentView.addSubview(headerView)
        glassView.contentView.addSubview(separatorView)
        glassView.contentView.addSubview(textView)

        headerView.addSubview(toggleButton)
        headerView.addSubview(filterControl)
        headerView.addSubview(copyButton)
        headerView.addSubview(clearButton)

        let hc = heightAnchor.constraint(equalToConstant: 38)
        heightConstraint = hc

        NSLayoutConstraint.activate([
            hc,
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),

            headerView.topAnchor.constraint(equalTo: glassView.contentView.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 38),

            separatorView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            separatorView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 12),
            separatorView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -12),
            separatorView.heightAnchor.constraint(equalToConstant: 0.5),

            toggleButton.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 14),
            toggleButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            clearButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -14),
            clearButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -12),
            copyButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            filterControl.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -10),
            filterControl.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            filterControl.heightAnchor.constraint(equalToConstant: 24),
            filterControl.widthAnchor.constraint(equalToConstant: 120),

            toggleButton.trailingAnchor.constraint(lessThanOrEqualTo: filterControl.leadingAnchor, constant: -8),

            textView.topAnchor.constraint(equalTo: separatorView.bottomAnchor, constant: 8),
            textView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 10),
            textView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -10),
            textView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor, constant: -10)
        ])
    }

    private func setupActions() {
        toggleButton.addTarget(self, action: #selector(didTapToggle), for: .touchUpInside)
        filterControl.addTarget(self, action: #selector(didChangeFilter), for: .valueChanged)
        copyButton.addTarget(self, action: #selector(didTapCopy), for: .touchUpInside)
        clearButton.addTarget(self, action: #selector(didTapClear), for: .touchUpInside)
    }

    @objc private func didTapToggle() {
        toggleExpanded()
    }

    @objc private func didChangeFilter() {
        selectedFilterIndex = filterControl.selectedSegmentIndex
        reloadLogs()
    }

    @objc private func didTapCopy() {
        UIPasteboard.general.string = DebugLogger.shared.exportText(minLevel: currentMinLevel())
        copyButton.setTitle("已复制", for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.setTitle("复制", for: .normal)
        }
    }

    @objc private func didTapClear() {
        DebugLogger.shared.clear()
        reloadLogs()
    }

    private func currentMinLevel() -> DebugLogLevel? {
        switch selectedFilterIndex {
        case 1: return .warn
        case 2: return .error
        default: return nil
        }
    }

    private func updateHeaderTitle() {
        let count = DebugLogger.shared.allEntries().count
        let symbolName = isExpanded ? "chevron.down" : "chevron.up"
        var cfg = toggleButton.configuration ?? .plain()
        cfg.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        )
        var title = AttributedString("Debug 日志 (\(count))")
        title.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        cfg.attributedTitle = title
        toggleButton.configuration = cfg
    }

    private func reloadLogs() {
        updateHeaderTitle()
        guard isExpanded else { return }
        let text = DebugLogger.shared.exportText(minLevel: currentMinLevel())
        textView.text = text.isEmpty ? "暂无日志..." : text
        let length = textView.text.utf16.count
        if length > 0 {
            textView.scrollRangeToVisible(NSRange(location: max(0, length - 1), length: 1))
        }
    }
}

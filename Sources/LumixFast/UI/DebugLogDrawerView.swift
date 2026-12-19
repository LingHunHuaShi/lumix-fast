import UIKit

/// Collapsible Liquid Glass in-app Debug Log drawer for on-device Wi-Fi & USB protocol troubleshooting.
@MainActor
public final class DebugLogDrawerView: UIView {
    private var isExpanded = false
    private var heightConstraint: NSLayoutConstraint?
    private var selectedFilterIndex = 0 // 0 = All, 1 = Warn+, 2 = Error

    private let glassView = LiquidGlassView(tone: .darkClear, cornerRadius: 18, isCapsule: true, interactive: true)

    private let headerView: UIView = {
        let v = UIView()
        v.backgroundColor = .clear
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let separatorView: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let toggleButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.titleLabel?.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        btn.setTitleColor(UIColor(red: 0.42, green: 0.96, blue: 0.65, alpha: 1.0), for: .normal)
        btn.contentHorizontalAlignment = .left
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }()

    private let filterControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ["ALL", "WRN", "ERR"])
        sc.selectedSegmentIndex = 0
        sc.overrideUserInterfaceStyle = .dark
        LiquidGlassFactory.styleSegmentedControl(sc, compact: true)
        sc.translatesAutoresizingMaskIntoConstraints = false
        sc.isHidden = true
        return sc
    }()

    private let copyButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("复制", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        btn.setTitleColor(.systemCyan, for: .normal)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isHidden = true
        return btn
    }()

    private let clearButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("清空", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        btn.setTitleColor(.systemPink, for: .normal)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isHidden = true
        return btn
    }()

    private let textView: UITextView = {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = UIColor.black.withAlphaComponent(0.32)
        tv.textColor = UIColor(white: 0.94, alpha: 1.0)
        tv.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.isHidden = true
        return tv
    }()

    nonisolated(unsafe) private var observerToken: (any NSObjectProtocol)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        overrideUserInterfaceStyle = .dark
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
                self?.reloadLogs()
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    public func toggleExpanded() {
        setExpanded(!isExpanded, animated: true)
    }

    public func setExpanded(_ expanded: Bool, animated: Bool) {
        isExpanded = expanded
        heightConstraint?.constant = expanded ? 260 : 36
        glassView.isCapsule = !expanded
        glassView.cornerRadiusValue = expanded ? 24 : 18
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

        let hc = heightAnchor.constraint(equalToConstant: 36)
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
            headerView.heightAnchor.constraint(equalToConstant: 36),

            separatorView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            separatorView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            separatorView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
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
            filterControl.widthAnchor.constraint(equalToConstant: 122),

            toggleButton.trailingAnchor.constraint(lessThanOrEqualTo: filterControl.leadingAnchor, constant: -8),

            textView.topAnchor.constraint(equalTo: separatorView.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor)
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
        let arrow = isExpanded ? "▼" : "▲"
        toggleButton.setTitle("\(arrow) Debug 日志 (\(count))", for: .normal)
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

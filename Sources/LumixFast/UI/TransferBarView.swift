import UIKit

/// Single-row ~56pt floating Liquid Glass capsule dock for the connected transfer gallery:
/// - Selection state: `[5 项 · 182 MB]` + optional `[原片 ⌄]` popup + prominent `[导入]` capsule.
/// - Transferring state: `[3/12 · 28.4 MB/s]` + thin progress bar + compact `×` cancel button.
@MainActor
public final class TransferBarView: UIView {
    public var onImportTapped: (() -> Void)?
    public var onCancelTapped: (() -> Void)?
    public var onFormatPreferenceChanged: ((ImportFormatPreference) -> Void)?

    private var currentPreference: ImportFormatPreference = .originalAll
    private var isCancelling = false

    private let glassView = GlassView(style: .regular, shape: .capsule, interactive: false)

    // MARK: - Idle Selection Row

    private let idleRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.alignment = .center
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let summaryLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        l.textColor = .label
        l.lineBreakMode = .byTruncatingTail
        l.setContentHuggingPriority(.defaultLow, for: .horizontal)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()

    /// Compact native popup button shown only when selection contains RAW+JPG pairs.
    private let formatPopupButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .capsule
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .systemBlue
        cfg.baseBackgroundColor = .systemBlue
        cfg.indicator = .popup
        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }()

    private let importButton: UIButton = {
        let btn = LiquidGlass.makeButton(
            title: L10n.tr("common.import"),
            systemImage: "arrow.down.circle.fill",
            role: .prominent,
            tint: .systemBlue,
            compact: true
        )
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }()

    // MARK: - Active Transfer Row

    private let activeRow: UIStackView = {
        let s = UIStackView()
        s.axis = .horizontal
        s.alignment = .center
        s.spacing = 12
        s.isHidden = true
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let progressTitleLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let speedLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        l.textColor = .systemGreen
        l.textAlignment = .right
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }()

    private let progressView: UIProgressView = {
        let pv = UIProgressView(progressViewStyle: .default)
        pv.progressTintColor = .systemBlue
        pv.trackTintColor = UIColor.tertiarySystemFill.withAlphaComponent(0.60)
        pv.layer.cornerRadius = 2
        pv.clipsToBounds = true
        pv.heightAnchor.constraint(equalToConstant: 4).isActive = true
        return pv
    }()

    private let cancelButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .capsule
        cfg.buttonSize = .small
        cfg.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        )
        cfg.baseForegroundColor = .systemRed
        cfg.baseBackgroundColor = .systemRed
        let btn = UIButton(configuration: cfg)
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        btn.widthAnchor.constraint(equalToConstant: 34).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 34).isActive = true
        return btn
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setupLayout()
        setupActions()
        rebuildFormatMenu()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        addSubview(glassView)

        idleRow.addArrangedSubview(summaryLabel)
        idleRow.addArrangedSubview(formatPopupButton)
        idleRow.addArrangedSubview(importButton)

        let activeLabelsRow = UIStackView(arrangedSubviews: [progressTitleLabel, speedLabel])
        activeLabelsRow.axis = .horizontal
        activeLabelsRow.alignment = .center
        activeLabelsRow.spacing = 8

        let progressStack = UIStackView(arrangedSubviews: [activeLabelsRow, progressView])
        progressStack.axis = .vertical
        progressStack.spacing = 6

        activeRow.addArrangedSubview(progressStack)
        activeRow.addArrangedSubview(cancelButton)

        glassView.contentView.addSubview(idleRow)
        glassView.contentView.addSubview(activeRow)

        NSLayoutConstraint.activate([
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassView.heightAnchor.constraint(equalToConstant: 56),

            idleRow.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 18),
            idleRow.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -10),
            idleRow.centerYAnchor.constraint(equalTo: glassView.contentView.centerYAnchor),

            activeRow.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 18),
            activeRow.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -11),
            activeRow.centerYAnchor.constraint(equalTo: glassView.contentView.centerYAnchor)
        ])
    }

    private func setupActions() {
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
        cancelButton.addTarget(self, action: #selector(didTapCancel), for: .touchUpInside)
    }

    private func rebuildFormatMenu() {
        var cfg = formatPopupButton.configuration ?? .tinted()
        var attr = AttributedString(currentPreference.shortTitle)
        attr.font = .systemFont(ofSize: 12.5, weight: .semibold)
        cfg.attributedTitle = attr
        formatPopupButton.configuration = cfg

        let actions = ImportFormatPreference.allCases.map { pref in
            UIAction(
                title: pref.title,
                state: (pref == currentPreference) ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                self.currentPreference = pref
                self.rebuildFormatMenu()
                self.onFormatPreferenceChanged?(pref)
            }
        }
        formatPopupButton.menu = UIMenu(title: L10n.tr("transfer_bar.format_menu_title"), children: actions)
    }

    @objc private func didTapImport() {
        onImportTapped?()
    }

    @objc private func didTapCancel() {
        guard !isCancelling else { return }
        isCancelling = true
        cancelButton.isEnabled = false
        speedLabel.text = L10n.tr("common.cancel") + "…"
        onCancelTapped?()
    }

    public func updateSelection(
        count: Int,
        totalBytes: Int64,
        preference: ImportFormatPreference,
        showFormatSelector: Bool = true
    ) {
        isCancelling = false
        cancelButton.isEnabled = true
        idleRow.isHidden = false
        activeRow.isHidden = true
        formatPopupButton.isHidden = !showFormatSelector
        if currentPreference != preference {
            currentPreference = preference
            rebuildFormatMenu()
        }

        if totalBytes > 0 {
            let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            summaryLabel.text = L10n.tr("transfer_bar.compact_summary", count, sizeText)
        } else {
            summaryLabel.text = L10n.tr("grid.section.items_count", count)
        }
        importButton.isEnabled = count > 0
    }

    public func beginTransfer(totalItems: Int, totalBytes: Int64, firstFilename: String) {
        isCancelling = false
        cancelButton.isEnabled = true
        idleRow.isHidden = true
        activeRow.isHidden = false
        progressTitleLabel.text = L10n.tr("transfer_bar.compact_progress", 0, totalItems, firstFilename)
        speedLabel.text = (totalBytes > 0) ? ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file) : ""
        progressView.setProgress(0, animated: false)
    }

    public func updateTransferProgress(_ snapshot: TransferProgressSnapshot) {
        idleRow.isHidden = true
        activeRow.isHidden = false

        let done = snapshot.completedItems + snapshot.failedCount
        progressTitleLabel.text = L10n.tr("transfer_bar.compact_progress", done, snapshot.totalItems, snapshot.currentFilename)
        if !isCancelling {
            speedLabel.text = snapshot.formattedETAText.map { "\(snapshot.formattedSpeed) · \($0)" } ?? snapshot.formattedSpeed
        }
        progressView.setProgress(Float(snapshot.fractionCompleted), animated: true)
    }
}

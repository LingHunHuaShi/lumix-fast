import UIKit

/// Compact floating Liquid Glass bottom dock handling both selection actions (native iOS format
/// popup menu + 1-tap import) and real-time high-speed transfer progress (MB/s + file count + cancel).
@MainActor
public final class TransferBarView: UIView {
    public var onImportTapped: (() -> Void)?
    public var onCancelTapped: (() -> Void)?
    public var onFormatPreferenceChanged: ((ImportFormatPreference) -> Void)?

    private var currentPreference: ImportFormatPreference = .originalAll

    private let glassView = GlassView(style: .regular, shape: .rounded(24), interactive: false)

    // Idle / selection state stack
    private let idleStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 10
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let summaryLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        l.textColor = .label
        l.setContentHuggingPriority(.defaultLow, for: .horizontal)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()

    /// Native iOS Pop-Up button for selecting import format (`原片全部` / `仅 JPG` / `仅 RAW`).
    private let formatPopupButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .capsule
        cfg.buttonSize = .mini
        cfg.baseForegroundColor = .systemBlue
        cfg.baseBackgroundColor = .systemBlue
        cfg.indicator = .popup
        let btn = UIButton(configuration: cfg)
        btn.showsMenuAsPrimaryAction = true
        btn.changesSelectionAsPrimaryAction = true
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }()

    private let importButton: UIButton = {
        let btn = LiquidGlass.makeButton(
            title: L10n.tr("transfer_bar.import_default"),
            systemImage: "arrow.down.circle.fill",
            role: .prominent,
            tint: .systemBlue
        )
        btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return btn
    }()

    // Transferring state stack
    private let activeStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 8
        s.isHidden = true
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let progressTitleLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let speedLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .bold)
        l.textColor = .systemGreen
        l.textAlignment = .right
        return l
    }()

    private let progressView: UIProgressView = {
        let pv = UIProgressView(progressViewStyle: .default)
        pv.progressTintColor = .systemBlue
        pv.trackTintColor = UIColor.tertiarySystemFill.withAlphaComponent(0.55)
        pv.layer.cornerRadius = 3
        pv.clipsToBounds = true
        pv.heightAnchor.constraint(equalToConstant: 6).isActive = true
        return pv
    }()

    private let currentFileLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        l.textColor = .secondaryLabel
        return l
    }()

    private let cancelButton: UIButton = {
        let btn = LiquidGlass.makeButton(
            title: L10n.tr("common.cancel"),
            systemImage: "xmark",
            role: .standard,
            tint: .systemRed,
            compact: true
        )
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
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

        let topRow = UIStackView(arrangedSubviews: [summaryLabel, formatPopupButton])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 8
        idleStack.addArrangedSubview(topRow)
        idleStack.addArrangedSubview(importButton)

        let activeTop = UIStackView(arrangedSubviews: [progressTitleLabel, speedLabel])
        activeTop.axis = .horizontal
        activeTop.distribution = .fill

        let activeBottom = UIStackView(arrangedSubviews: [currentFileLabel, cancelButton])
        activeBottom.axis = .horizontal
        activeBottom.alignment = .center
        activeBottom.spacing = 8

        activeStack.addArrangedSubview(activeTop)
        activeStack.addArrangedSubview(progressView)
        activeStack.addArrangedSubview(activeBottom)

        glassView.contentView.addSubview(idleStack)
        glassView.contentView.addSubview(activeStack)

        NSLayoutConstraint.activate([
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),

            idleStack.topAnchor.constraint(equalTo: glassView.contentView.topAnchor, constant: 12),
            idleStack.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 16),
            idleStack.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -16),
            idleStack.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor, constant: -12),

            activeStack.topAnchor.constraint(equalTo: glassView.contentView.topAnchor, constant: 12),
            activeStack.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor, constant: 16),
            activeStack.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor, constant: -16),
            activeStack.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor, constant: -12)
        ])
    }

    private func setupActions() {
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
        cancelButton.addTarget(self, action: #selector(didTapCancel), for: .touchUpInside)
    }

    private func rebuildFormatMenu() {
        let actions = ImportFormatPreference.allCases.map { pref in
            UIAction(
                title: pref.title,
                state: (pref == currentPreference) ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                self.currentPreference = pref
                self.onFormatPreferenceChanged?(pref)
            }
        }
        formatPopupButton.menu = UIMenu(title: L10n.tr("format.menu_title"), children: actions)
    }

    @objc private func didTapImport() {
        onImportTapped?()
    }

    @objc private func didTapCancel() {
        onCancelTapped?()
    }

    public func updateSelection(count: Int, totalBytes: Int64, preference: ImportFormatPreference) {
        idleStack.isHidden = false
        activeStack.isHidden = true
        if currentPreference != preference {
            currentPreference = preference
            rebuildFormatMenu()
        }

        let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        summaryLabel.text = L10n.tr("transfer_bar.selection_summary", count, sizeText)
        LiquidGlass.configure(
            importButton,
            title: L10n.tr("transfer_bar.import_count", count, preference.title),
            systemImage: "arrow.down.circle.fill",
            role: .prominent,
            tint: .systemBlue
        )
        importButton.isEnabled = count > 0
    }

    public func updateTransferProgress(_ snapshot: TransferProgressSnapshot) {
        idleStack.isHidden = true
        activeStack.isHidden = false

        let done = snapshot.completedItems + snapshot.failedCount
        progressTitleLabel.text = L10n.tr("transfer_bar.importing_progress", done, snapshot.totalItems)
        speedLabel.text = snapshot.formattedSpeed
        progressView.setProgress(Float(snapshot.fractionCompleted), animated: true)

        let bytesDone = ByteCountFormatter.string(fromByteCount: snapshot.bytesTransferred, countStyle: .file)
        let bytesTotal = ByteCountFormatter.string(fromByteCount: snapshot.totalBytes, countStyle: .file)
        currentFileLabel.text = "\(snapshot.currentFilename) (\(bytesDone) / \(bytesTotal))"
    }
}

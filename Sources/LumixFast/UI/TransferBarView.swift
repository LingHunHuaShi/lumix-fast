import UIKit

/// Floating bottom bar handling both selection actions (format preference + 1-tap import)
/// and real-time high-speed transfer progress (MB/s + file count + cancel).
@MainActor
public final class TransferBarView: UIView {
    public var onImportTapped: (() -> Void)?
    public var onCancelTapped: (() -> Void)?
    public var onFormatPreferenceChanged: ((ImportFormatPreference) -> Void)?

    private let blurView: UIVisualEffectView = {
        let v = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        v.layer.cornerRadius = 16
        v.clipsToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    // Idle / selection state stack
    private let idleStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let summaryLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .label
        return l
    }()

    private let formatControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ImportFormatPreference.allCases.map(\.title))
        sc.selectedSegmentIndex = 0
        return sc
    }()

    private let importButton: UIButton = {
        var cfg = UIButton.Configuration.filled()
        cfg.cornerStyle = .medium
        cfg.baseBackgroundColor = .systemBlue
        cfg.baseForegroundColor = .white
        cfg.title = "极速导入相册"
        cfg.image = UIImage(systemName: "arrow.down.circle.fill")
        cfg.imagePadding = 6
        let btn = UIButton(configuration: cfg)
        btn.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return btn
    }()

    // Transferring state stack
    private let activeStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 6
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
        l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        l.textColor = .systemGreen
        l.textAlignment = .right
        return l
    }()

    private let progressView: UIProgressView = {
        let pv = UIProgressView(progressViewStyle: .default)
        pv.progressTintColor = .systemBlue
        return pv
    }()

    private let currentFileLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        l.textColor = .secondaryLabel
        return l
    }()

    private let cancelButton: UIButton = {
        var cfg = UIButton.Configuration.tinted()
        cfg.baseForegroundColor = .systemRed
        cfg.baseBackgroundColor = .systemRed
        cfg.title = "取消"
        cfg.buttonSize = .small
        return UIButton(configuration: cfg)
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setupLayout()
        setupActions()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        addSubview(blurView)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)

        let topRow = UIStackView(arrangedSubviews: [summaryLabel])
        topRow.axis = .horizontal
        idleStack.addArrangedSubview(topRow)
        idleStack.addArrangedSubview(formatControl)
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

        blurView.contentView.addSubview(idleStack)
        blurView.contentView.addSubview(activeStack)

        NSLayoutConstraint.activate([
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            idleStack.topAnchor.constraint(equalTo: blurView.contentView.topAnchor, constant: 12),
            idleStack.leadingAnchor.constraint(equalTo: blurView.contentView.leadingAnchor, constant: 14),
            idleStack.trailingAnchor.constraint(equalTo: blurView.contentView.trailingAnchor, constant: -14),
            idleStack.bottomAnchor.constraint(equalTo: blurView.contentView.bottomAnchor, constant: -12),

            activeStack.topAnchor.constraint(equalTo: blurView.contentView.topAnchor, constant: 12),
            activeStack.leadingAnchor.constraint(equalTo: blurView.contentView.leadingAnchor, constant: 14),
            activeStack.trailingAnchor.constraint(equalTo: blurView.contentView.trailingAnchor, constant: -14),
            activeStack.bottomAnchor.constraint(equalTo: blurView.contentView.bottomAnchor, constant: -12)
        ])
    }

    private func setupActions() {
        importButton.addTarget(self, action: #selector(didTapImport), for: .touchUpInside)
        cancelButton.addTarget(self, action: #selector(didTapCancel), for: .touchUpInside)
        formatControl.addTarget(self, action: #selector(didChangeFormat), for: .valueChanged)
    }

    @objc private func didTapImport() {
        onImportTapped?()
    }

    @objc private func didTapCancel() {
        onCancelTapped?()
    }

    @objc private func didChangeFormat() {
        if let pref = ImportFormatPreference(rawValue: formatControl.selectedSegmentIndex) {
            onFormatPreferenceChanged?(pref)
        }
    }

    public func updateSelection(count: Int, totalBytes: Int64, preference: ImportFormatPreference) {
        idleStack.isHidden = false
        activeStack.isHidden = true
        formatControl.selectedSegmentIndex = preference.rawValue

        let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        summaryLabel.text = "已选 \(count) 张 · 预计 \(sizeText)"
        var cfg = importButton.configuration
        cfg?.title = "导入 \(count) 张（\(preference.title)）"
        importButton.configuration = cfg
        importButton.isEnabled = count > 0
    }

    public func updateTransferProgress(_ snapshot: TransferProgressSnapshot) {
        idleStack.isHidden = true
        activeStack.isHidden = false

        let done = snapshot.completedItems + snapshot.failedCount
        progressTitleLabel.text = "正在导入 \(done)/\(snapshot.totalItems)"
        speedLabel.text = snapshot.formattedSpeed
        progressView.setProgress(Float(snapshot.fractionCompleted), animated: true)

        let bytesDone = ByteCountFormatter.string(fromByteCount: snapshot.bytesTransferred, countStyle: .file)
        let bytesTotal = ByteCountFormatter.string(fromByteCount: snapshot.totalBytes, countStyle: .file)
        currentFileLabel.text = "\(snapshot.currentFilename) (\(bytesDone) / \(bytesTotal))"
    }
}

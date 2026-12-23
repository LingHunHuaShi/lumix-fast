import UIKit
import UniformTypeIdentifiers

/// Dedicated USB-C connection flow screen pushed from `TransferHubViewController`.
///
/// Presents camera USB preparation steps (`USB 供电 = 关`, `USB 模式 = PC(Storage)`) and
/// clean entry points for both External Storage folder mounting (SD card readers & PC Storage)
/// and automatic USB-C PTP discovery (`ImageCaptureCore`).
@MainActor
public final class USBConnectFlowViewController: UIViewController {
    private let hub: CameraSessionHub
    private let onConnected: (any CameraPhotoSource) -> Void
    private var isScanningPTP = false

    private let scrollView: UIScrollView = {
        let sv = UIScrollView()
        sv.alwaysBounceVertical = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let contentStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.spacing = 16
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let checklistCard: UIView = {
        let v = UIView()
        v.backgroundColor = .secondarySystemGroupedBackground
        v.layer.cornerRadius = 20
        v.layer.cornerCurve = .continuous
        return v
    }()

    private let statusBanner: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.12)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let statusSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        ai.color = .systemIndigo
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .systemIndigo
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let pickFolderButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "选择 SD 卡 / LUMIX 目录",
            systemImage: "folder.fill",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let autoScanPTPButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: "自动扫描 USB-C 设备",
            systemImage: "cable.connector",
            role: .standard,
            tint: .systemIndigo
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }()

    public init(hub: CameraSessionHub, onConnected: @escaping (any CameraPhotoSource) -> Void) {
        self.hub = hub
        self.onConnected = onConnected
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "USB-C 连接"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        setupLayout()
        setupActions()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent {
            hub.usbPTPSource.onStateChange = nil
        }
    }

    private func setupLayout() {
        view.addSubview(scrollView)
        scrollView.addSubview(contentStack)

        // 1. Preparation checklist card
        let checklistTitle = UILabel()
        checklistTitle.text = "连接前检查（相机直连必看）"
        checklistTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        checklistTitle.textColor = .label

        let checklistBody = UILabel()
        checklistBody.text = """
        1. 相机菜单 → 设置(扳手) → IN/OUT → USB：
           • USB 供电 = 关 (OFF)（防止 iPhone 4.5W 供电冲突掉线）
           • USB 模式 = PC(Storage)（勿选 PC(Tether)）
        2. 使用 USB 3.0 / 10Gbps 数据线直连 iPhone，或直接插 USB-C UHS-II SD 读卡器
        3. 若机身屏幕弹出 USB 模式选择，选择「PC(Storage)」即可
        """
        checklistBody.font = .systemFont(ofSize: 13.5, weight: .regular)
        checklistBody.textColor = .secondaryLabel
        checklistBody.numberOfLines = 0

        let checkStack = UIStackView(arrangedSubviews: [checklistTitle, checklistBody])
        checkStack.axis = .vertical
        checkStack.spacing = 8
        checkStack.translatesAutoresizingMaskIntoConstraints = false
        checklistCard.addSubview(checkStack)

        // 2. Status banner
        statusBanner.addSubview(statusSpinner)
        statusBanner.addSubview(statusLabel)

        // 3. Option 1: External Storage (Folder Picker) — Recommended
        let folderCard = makeOptionCard(
            icon: "externaldrive.connected.to.line.below",
            tint: .systemBlue,
            badge: "推荐 · 最高 260 MB/s",
            title: "直读 SD 卡 / LUMIX 存储卷",
            detail: "支持 USB-C UHS-II 读卡器（双卡自由切换）及相机 PC(Storage) 挂载卷，只读访问绝不修改原卡文件。",
            button: pickFolderButton
        )

        // 4. Option 2: USB Auto Discovery (ImageCaptureCore)
        let ptpCard = makeOptionCard(
            icon: "cable.connector",
            tint: .systemIndigo,
            badge: "自动发现",
            title: "USB-C 自动扫描设备",
            detail: "通过系统 ImageCaptureCore 自动识别已插入的相机或读卡器，适合快速免选目录连接。",
            button: autoScanPTPButton
        )

        contentStack.addArrangedSubview(checklistCard)
        contentStack.addArrangedSubview(statusBanner)
        contentStack.addArrangedSubview(folderCard)
        contentStack.addArrangedSubview(ptpCard)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -20),

            checkStack.topAnchor.constraint(equalTo: checklistCard.topAnchor, constant: 16),
            checkStack.bottomAnchor.constraint(equalTo: checklistCard.bottomAnchor, constant: -16),
            checkStack.leadingAnchor.constraint(equalTo: checklistCard.leadingAnchor, constant: 16),
            checkStack.trailingAnchor.constraint(equalTo: checklistCard.trailingAnchor, constant: -16),

            statusSpinner.leadingAnchor.constraint(equalTo: statusBanner.leadingAnchor, constant: 12),
            statusSpinner.centerYAnchor.constraint(equalTo: statusBanner.centerYAnchor),
            statusLabel.topAnchor.constraint(equalTo: statusBanner.topAnchor, constant: 10),
            statusLabel.bottomAnchor.constraint(equalTo: statusBanner.bottomAnchor, constant: -10),
            statusLabel.leadingAnchor.constraint(equalTo: statusSpinner.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(equalTo: statusBanner.trailingAnchor, constant: -12)
        ])
    }

    private func makeOptionCard(
        icon: String,
        tint: UIColor,
        badge: String,
        title: String,
        detail: String,
        button: UIButton
    ) -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous

        let iconBg = UIView()
        iconBg.backgroundColor = tint.withAlphaComponent(0.14)
        iconBg.layer.cornerRadius = 11
        iconBg.layer.cornerCurve = .continuous
        iconBg.translatesAutoresizingMaskIntoConstraints = false
        iconBg.widthAnchor.constraint(equalToConstant: 36).isActive = true
        iconBg.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let iv = UIImageView(image: UIImage(
            systemName: icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        ))
        iv.tintColor = tint
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        iconBg.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.centerXAnchor.constraint(equalTo: iconBg.centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: iconBg.centerYAnchor)
        ])

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .label

        let badgeLabel = UILabel()
        badgeLabel.text = badge
        badgeLabel.font = .systemFont(ofSize: 12, weight: .medium)
        badgeLabel.textColor = tint

        let headerText = UIStackView(arrangedSubviews: [titleLabel, badgeLabel])
        headerText.axis = .vertical
        headerText.spacing = 2

        let headerRow = UIStackView(arrangedSubviews: [iconBg, headerText])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 12

        let detailLabel = UILabel()
        detailLabel.text = detail
        detailLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [headerRow, detailLabel, button])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16)
        ])
        return card
    }

    private func setupActions() {
        pickFolderButton.addTarget(self, action: #selector(didTapPickFolder), for: .touchUpInside)
        autoScanPTPButton.addTarget(self, action: #selector(didTapAutoScanPTP), for: .touchUpInside)
    }

    @objc private func didTapPickFolder() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    @objc private func didTapAutoScanPTP() {
        guard !isScanningPTP else { return }
        isScanningPTP = true
        autoScanPTPButton.isEnabled = false
        pickFolderButton.isEnabled = false
        statusBanner.isHidden = false
        statusSpinner.startAnimating()
        statusLabel.text = "正在扫描已连接的 USB-C 相机 / 读卡器..."

        hub.usbPTPSource.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.statusLabel.text = state.statusSummary
            }
        }

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isScanningPTP = false
                self.autoScanPTPButton.isEnabled = true
                self.pickFolderButton.isEnabled = true
                self.statusSpinner.stopAnimating()
            }
            do {
                try await self.hub.usbPTPSource.connect()
                self.statusBanner.isHidden = true
                self.onConnected(self.hub.usbPTPSource)
            } catch {
                self.statusBanner.isHidden = true
                DebugLogger.shared.error("USB", "自动发现 USB 失败: \(error.localizedDescription)")
                self.showGlassToast(error.localizedDescription)
            }
        }
    }
}

// MARK: - UIDocumentPickerDelegate

extension USBConnectFlowViewController: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let folderURL = urls.first else { return }
        pickFolderButton.isEnabled = false
        autoScanPTPButton.isEnabled = false
        statusBanner.isHidden = false
        statusSpinner.startAnimating()
        statusLabel.text = "正在扫描目录中的照片与原片..."

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pickFolderButton.isEnabled = true
                self.autoScanPTPButton.isEnabled = true
                self.statusSpinner.stopAnimating()
                self.statusBanner.isHidden = true
            }
            do {
                _ = try await self.hub.usbStorageSource.attachFolder(url: folderURL)
                self.onConnected(self.hub.usbStorageSource)
            } catch {
                DebugLogger.shared.error("USBStorage", "读取目录失败: \(error.localizedDescription)")
                self.showGlassToast("读取目录失败: \(error.localizedDescription)")
            }
        }
    }
}

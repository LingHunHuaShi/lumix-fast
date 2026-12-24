import UIKit
import UniformTypeIdentifiers

/// Dedicated USB-C connection flow screen pushed from `TransferHubViewController`.
///
/// Keeps daily USB workflow crisp and uncluttered: a 1-line preparation callout linking to the
/// `?` native `.medium()` checklist sheet, plus two clean grouped connection cards.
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
        s.spacing = 14
        s.alignment = .fill
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    private let tipRow: UIControl = {
        let c = UIControl()
        c.backgroundColor = .secondarySystemGroupedBackground
        c.layer.cornerRadius = 14
        c.layer.cornerCurve = .continuous
        return c
    }()

    private let statusBanner: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let statusSpinner: UIActivityIndicatorView = {
        let ai = UIActivityIndicatorView(style: .medium)
        ai.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        ai.color = .systemBlue
        ai.translatesAutoresizingMaskIntoConstraints = false
        return ai
    }()

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13.5, weight: .medium)
        l.textColor = .systemBlue
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let pickFolderButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("usb_flow.folder.button_short"),
            systemImage: "folder.fill",
            role: .prominent,
            tint: .systemBlue
        )
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return b
    }()

    private let autoScanPTPButton: UIButton = {
        let b = LiquidGlass.makeButton(
            title: L10n.tr("usb_flow.ptp.button"),
            systemImage: "cable.connector",
            role: .standard,
            tint: .systemBlue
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
        title = L10n.tr("usb_flow.title")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"),
            style: .plain,
            target: self,
            action: #selector(didTapHelp)
        )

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

        // Compact 1-line preparation callout (tapping opens full ? checklist sheet)
        let tipIcon = UIImageView(image: UIImage(
            systemName: "info.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        ))
        tipIcon.tintColor = .systemBlue
        tipIcon.setContentHuggingPriority(.required, for: .horizontal)

        let tipLabel = UILabel()
        tipLabel.text = L10n.tr("usb_flow.tip_banner")
        tipLabel.font = .systemFont(ofSize: 13, weight: .medium)
        tipLabel.textColor = .secondaryLabel
        tipLabel.numberOfLines = 2

        let tipChevron = UIImageView(image: UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        ))
        tipChevron.tintColor = .tertiaryLabel
        tipChevron.setContentHuggingPriority(.required, for: .horizontal)

        let tipStack = UIStackView(arrangedSubviews: [tipIcon, tipLabel, tipChevron])
        tipStack.axis = .horizontal
        tipStack.alignment = .center
        tipStack.spacing = 10
        tipStack.isUserInteractionEnabled = false
        tipStack.translatesAutoresizingMaskIntoConstraints = false
        tipRow.addSubview(tipStack)

        statusBanner.addSubview(statusSpinner)
        statusBanner.addSubview(statusLabel)

        let folderCard = makeOptionCard(
            icon: "externaldrive.connected.to.line.below",
            tint: .systemBlue,
            title: L10n.tr("usb_flow.folder.title_short"),
            detail: L10n.tr("usb_flow.folder.detail_short"),
            button: pickFolderButton
        )

        let ptpCard = makeOptionCard(
            icon: "cable.connector",
            tint: .systemIndigo,
            title: L10n.tr("usb_flow.ptp.title_short"),
            detail: L10n.tr("usb_flow.ptp.detail_short"),
            button: autoScanPTPButton
        )

        contentStack.addArrangedSubview(tipRow)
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
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),

            tipStack.topAnchor.constraint(equalTo: tipRow.topAnchor, constant: 12),
            tipStack.bottomAnchor.constraint(equalTo: tipRow.bottomAnchor, constant: -12),
            tipStack.leadingAnchor.constraint(equalTo: tipRow.leadingAnchor, constant: 14),
            tipStack.trailingAnchor.constraint(equalTo: tipRow.trailingAnchor, constant: -14),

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
        title: String,
        detail: String,
        button: UIButton
    ) -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = LumixTheme.cardCornerRadius
        card.layer.cornerCurve = .continuous

        let iconView = UIImageView(image: LumixTheme.settingsIcon(systemName: icon, backgroundColor: tint, size: 36))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 36).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 16.5, weight: .semibold)
        titleLabel.textColor = .label

        let detailLabel = UILabel()
        detailLabel.text = detail
        detailLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0

        let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        textStack.axis = .vertical
        textStack.spacing = 3

        let headerRow = UIStackView(arrangedSubviews: [iconView, textStack])
        headerRow.axis = .horizontal
        headerRow.alignment = .top
        headerRow.spacing = 12

        let stack = UIStackView(arrangedSubviews: [headerRow, button])
        stack.axis = .vertical
        stack.spacing = 14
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
        tipRow.addTarget(self, action: #selector(didTapHelp), for: .touchUpInside)
        pickFolderButton.addTarget(self, action: #selector(didTapPickFolder), for: .touchUpInside)
        autoScanPTPButton.addTarget(self, action: #selector(didTapAutoScanPTP), for: .touchUpInside)
    }

    @objc private func didTapHelp() {
        InfoSheetViewController.present(
            from: self,
            title: L10n.tr("usb_flow.help.title"),
            sections: ConnectionHelpSheets.usbSections()
        )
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
        statusLabel.text = L10n.tr("usb_flow.status.scanning_short")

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
        statusLabel.text = L10n.tr("usb_flow.status.scanning_media")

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
                self.showGlassToast(L10n.tr("usb_flow.toast.folder_failed", error.localizedDescription))
            }
        }
    }
}

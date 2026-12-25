import UIKit

/// Shared `@MainActor` session hub uniting the Transfer tab and Settings tab so Bluetooth,
/// Wi-Fi mode, manual IP, and import history state stay strictly synchronized across tabs.
@MainActor
public final class CameraSessionHub {
    public static let wifiModeDidChangeNotification = Notification.Name("LumixFast.CameraSessionHub.wifiModeDidChange")
    public static let importHistoryDidResetNotification = Notification.Name("LumixFast.CameraSessionHub.importHistoryDidReset")
    public static let bleWorkflowDidChangeNotification = Notification.Name("LumixFast.CameraSessionHub.bleWorkflowDidChange")

    public let labWiFiSource = LumixLabWiFiSource()
    public let wifiSource = WiFiCameraSource()
    public let usbPTPSource = USBPTPCameraSource()
    public let usbStorageSource = ExternalVolumePhotoSource()
    public let transferCoordinator = TransferCoordinator()

    public private(set) var wifiMode: WiFiConnectionMode = LumixLabStore.loadWiFiConnectionMode()
    public private(set) var latestBLEWorkflowState: LumixLabWorkflowState

    /// Tracks whichever camera source currently has an active connected transfer session.
    public weak var activeConnectedSource: (any CameraPhotoSource)?

    public init() {
        self.latestBLEWorkflowState = labWiFiSource.currentWorkflowState
        labWiFiSource.onWorkflowStateChange = { [weak self] workflow in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestBLEWorkflowState = workflow
                NotificationCenter.default.post(name: Self.bleWorkflowDidChangeNotification, object: self)
            }
        }
        if wifiMode == .bluetoothLab {
            labWiFiSource.startBLEIfNeeded()
        }
    }

    public var preferredWiFiSource: any CameraPhotoSource {
        (wifiMode == .bluetoothLab) ? labWiFiSource : wifiSource
    }

    public func setWiFiMode(_ mode: WiFiConnectionMode) {
        guard mode != wifiMode else { return }
        let previous = preferredWiFiSource
        wifiMode = mode
        LumixLabStore.saveWiFiConnectionMode(mode)

        if mode == .bluetoothLab {
            labWiFiSource.startBLEIfNeeded()
        }

        Task {
            if await previous.currentState.isConnected {
                await previous.disconnect()
            }
        }

        NotificationCenter.default.post(name: Self.wifiModeDidChangeNotification, object: self)
    }

    public func notifyImportHistoryReset() {
        NotificationCenter.default.post(name: Self.importHistoryDidResetNotification, object: self)
    }
}

// MARK: - Shared Liquid Glass Toast Presenter

public extension UIViewController {
    /// Displays a transient native Liquid Glass capsule toast cleanly pinned beneath the navigation bar.
    func showGlassToast(_ message: String) {
        let toastTag = 0x4C58_5453
        let hostView: UIView = view
        for old in hostView.subviews where old.tag == toastTag {
            old.tag = 0
            UIView.animate(withDuration: 0.15) {
                old.alpha = 0
            } completion: { _ in
                old.removeFromSuperview()
            }
        }
        let toastGlass = GlassView(style: .regular, shape: .capsule)
        toastGlass.tag = toastTag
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

        hostView.addSubview(toastGlass)
        NSLayoutConstraint.activate([
            toastGlass.centerXAnchor.constraint(equalTo: hostView.centerXAnchor),
            toastGlass.topAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.topAnchor, constant: 10),
            toastGlass.leadingAnchor.constraint(greaterThanOrEqualTo: hostView.leadingAnchor, constant: 24),
            toastGlass.trailingAnchor.constraint(lessThanOrEqualTo: hostView.trailingAnchor, constant: -24),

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

import UIKit

@MainActor
public final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    public var window: UIWindow?
    private let sessionHub = CameraSessionHub()
    private nonisolated(unsafe) var languageObserver: (any NSObjectProtocol)?

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    public func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = makeRootTabBarController(selectedIndex: 0)
        window.makeKeyAndVisible()
        self.window = window

        languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.languageDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadRootInterfaceForLanguageChange()
            }
        }
    }

    private func makeRootTabBarController(selectedIndex: Int) -> UITabBarController {
        // Tab 1: Transfer (Connection Hub -> Wi-Fi / USB Flow -> Connected Transfer Gallery)
        let transferHubVC = TransferHubViewController(hub: sessionHub)
        let transferNav = UINavigationController(rootViewController: transferHubVC)
        transferNav.navigationBar.prefersLargeTitles = true
        transferNav.tabBarItem = UITabBarItem(
            title: L10n.tr("tab.transfer"),
            image: UIImage(systemName: "arrow.down.circle"),
            selectedImage: UIImage(systemName: "arrow.down.circle.fill")
        )

        // Tab 2: Albums (Imported Library grouped by date with RAW/RAW+JPG badges)
        let albumsVC = ImportedGalleryViewController()
        let albumsNav = UINavigationController(rootViewController: albumsVC)
        albumsNav.navigationBar.prefersLargeTitles = true
        albumsNav.tabBarItem = UITabBarItem(
            title: L10n.tr("tab.albums"),
            image: UIImage(systemName: "photo.on.rectangle.angled"),
            selectedImage: UIImage(systemName: "photo.fill.on.rectangle.fill")
        )

        // Tab 3: Settings (Preferences + Language Switcher + Full-Screen Debug Logs)
        let settingsVC = SettingsViewController(hub: sessionHub)
        let settingsNav = UINavigationController(rootViewController: settingsVC)
        settingsNav.navigationBar.prefersLargeTitles = true
        settingsNav.tabBarItem = UITabBarItem(
            title: L10n.tr("tab.settings"),
            image: UIImage(systemName: "gearshape"),
            selectedImage: UIImage(systemName: "gearshape.fill")
        )

        let tabBarController = UITabBarController()
        tabBarController.viewControllers = [transferNav, albumsNav, settingsNav]
        tabBarController.selectedIndex = max(0, min(selectedIndex, 2))
        albumsVC.onRequestSwitchToTransferTab = { [weak tabBarController] in
            tabBarController?.selectedIndex = 0
        }
        return tabBarController
    }

    private func reloadRootInterfaceForLanguageChange() {
        guard let window else { return }
        let currentIndex = (window.rootViewController as? UITabBarController)?.selectedIndex ?? 2
        let rebuilt = makeRootTabBarController(selectedIndex: currentIndex)
        UIView.transition(
            with: window,
            duration: 0.22,
            options: [.transitionCrossDissolve, .allowAnimatedContent]
        ) {
            window.rootViewController = rebuilt
        } completion: { _ in
            if let nav = rebuilt.selectedViewController as? UINavigationController,
               let top = nav.topViewController {
                top.showGlassToast(
                    L10n.tr("settings.language.switched", L10n.currentLanguage.nativeDisplayName)
                )
            }
        }
    }
}

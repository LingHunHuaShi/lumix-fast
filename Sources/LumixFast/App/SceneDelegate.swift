import UIKit

@MainActor
public final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    public var window: UIWindow?
    private let sessionHub = CameraSessionHub()

    public func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)

        // Tab 1: 传输 (Connection Hub -> Wi-Fi / USB Flow -> Connected Transfer Gallery)
        let transferHubVC = TransferHubViewController(hub: sessionHub)
        let transferNav = UINavigationController(rootViewController: transferHubVC)
        transferNav.navigationBar.prefersLargeTitles = true
        transferNav.tabBarItem = UITabBarItem(
            title: "传输",
            image: UIImage(systemName: "arrow.down.circle"),
            selectedImage: UIImage(systemName: "arrow.down.circle.fill")
        )

        // Tab 2: 相册 (Imported Library grouped by date with RAW/RAW+JPG badges)
        let albumsVC = ImportedGalleryViewController()
        let albumsNav = UINavigationController(rootViewController: albumsVC)
        albumsNav.navigationBar.prefersLargeTitles = true
        albumsNav.tabBarItem = UITabBarItem(
            title: "相册",
            image: UIImage(systemName: "photo.on.rectangle.angled"),
            selectedImage: UIImage(systemName: "photo.fill.on.rectangle.fill")
        )

        // Tab 3: 设置 (Preferences + Relocated Full-Screen Debug Logs)
        let settingsVC = SettingsViewController(hub: sessionHub)
        let settingsNav = UINavigationController(rootViewController: settingsVC)
        settingsNav.navigationBar.prefersLargeTitles = true
        settingsNav.tabBarItem = UITabBarItem(
            title: "设置",
            image: UIImage(systemName: "gearshape"),
            selectedImage: UIImage(systemName: "gearshape.fill")
        )

        let tabBarController = UITabBarController()
        tabBarController.viewControllers = [transferNav, albumsNav, settingsNav]
        albumsVC.onRequestSwitchToTransferTab = { [weak tabBarController] in
            tabBarController?.selectedIndex = 0
        }

        window.rootViewController = tabBarController
        window.makeKeyAndVisible()
        self.window = window
    }
}

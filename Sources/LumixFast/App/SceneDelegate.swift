import UIKit

@MainActor
public final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    public var window: UIWindow?

    public func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)

        let cameraVC = MainGalleryViewController()
        let cameraNav = UINavigationController(rootViewController: cameraVC)
        cameraNav.navigationBar.prefersLargeTitles = false
        LiquidGlass.configureNavigationBar(cameraNav.navigationBar)
        cameraNav.tabBarItem = UITabBarItem(
            title: "相机",
            image: UIImage(systemName: "camera"),
            selectedImage: UIImage(systemName: "camera.fill")
        )

        let importedVC = ImportedGalleryViewController()
        let importedNav = UINavigationController(rootViewController: importedVC)
        importedNav.navigationBar.prefersLargeTitles = false
        LiquidGlass.configureNavigationBar(importedNav.navigationBar)
        importedNav.tabBarItem = UITabBarItem(
            title: "已导入",
            image: UIImage(systemName: "photo.stack"),
            selectedImage: UIImage(systemName: "photo.stack.fill")
        )

        let tabBarController = UITabBarController()
        tabBarController.viewControllers = [cameraNav, importedNav]
        importedVC.onRequestSwitchToCameraTab = { [weak tabBarController] in
            tabBarController?.selectedIndex = 0
        }

        window.rootViewController = tabBarController
        window.makeKeyAndVisible()
        self.window = window
    }
}

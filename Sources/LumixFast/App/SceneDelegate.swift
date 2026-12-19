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
        let rootVC = MainGalleryViewController()
        let nav = UINavigationController(rootViewController: rootVC)
        nav.navigationBar.prefersLargeTitles = false
        LiquidGlassFactory.configureTransparentNavigationBar(nav.navigationBar)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        self.window = window
    }
}

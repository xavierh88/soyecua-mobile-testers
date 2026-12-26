import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var rootViewController: ViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let initialURL = connectionOptions.userActivities
            .first(where: { $0.activityType == NSUserActivityTypeBrowsingWeb })?
            .webpageURL

        let vc = ViewController(initialURL: initialURL)
        self.rootViewController = vc

        let win = UIWindow(windowScene: windowScene)
        win.rootViewController = vc
        win.backgroundColor = .white
        win.makeKeyAndVisible()
        self.window = win
    }

    // Universal Links while app is running (https://soyecua.com/ciudad/..., /unete, etc.)
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL else { return }
        rootViewController?.openSoyEcuaURL(url)
    }
}

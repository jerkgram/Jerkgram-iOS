import UIKit
import Display

// A bare app hosting `DisplayAccessibilityTests`. The tests need a running UIApplication: without one,
// `CADisplayLink(target:selector:)` returns nil and `ListViewImpl.init` traps. Class names match
// `//Tests/Common:Main`'s `UIApplicationMain(…, @"Application", @"AppDelegate")`. Display is imported so the host
// links it (and AsyncDisplayKit) and the test bundle uses the host's copy.

private let linkDisplay: Any.Type = ListViewImpl.self

@objc(Application)
final class Application: UIApplication {
}

@objc(AppDelegate)
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default", sessionRole: session.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

// KeyboardNavigationTests observes the active scene's key window and its
// keyboardLayoutGuide. Bind the window to its scene before installing the root.
@objc(SceneDelegate)
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        self.window = window
        window.makeKeyAndVisible()
    }
}

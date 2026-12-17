#if os(iOS)
import SwiftUI
import UIKit

/// UIKit 场景入口：需要自己的根视图控制器才能做 iPad 指针锁定。
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    @MainActor static var adopted: [SceneDelegate] = []
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 0.3.0 及以前是 SwiftUI 入口，系统会恢复旧场景会话，其场景代理是 SwiftUI 的类，升级后会黑屏。
        // 场景连接时若代理不是 SceneDelegate，就换成自己的并手动搭窗口。
        NotificationCenter.default.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            MainActor.assumeIsolated {
                guard !(scene.delegate is SceneDelegate) else { return }
                NSLog("MacRemote: adopting restored scene with %@", String(describing: scene.delegate.map { type(of: $0) }))
                let delegate = SceneDelegate()
                AppDelegate.adopted.append(delegate)
                scene.delegate = delegate
                delegate.setUp(scene, urls: [])
            }
        }
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default", sessionRole: session.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

@MainActor
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let model = AppModel()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        setUp(windowScene, urls: connectionOptions.urlContexts.map(\.url))
    }

    func setUp(_ windowScene: UIWindowScene, urls: [URL]) {
        guard window == nil else { return }
        let window = UIWindow(windowScene: windowScene)
        let root = RootHostingController(rootView: AnyView(HomeView().environmentObject(model).environmentObject(PointerLock.shared)))
        PointerLock.shared.host = root
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        if let url = urls.first { model.handle(url: url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { model.handle(url: url) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if window == nil, let ws = scene as? UIWindowScene { setUp(ws, urls: []) }
        model.session?.resume()
        model.autoConnectIfNeeded()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        model.session?.suspend()
    }
}
#else
@main
enum MacRemoteUnsupported {
    static func main() { print("MacRemote 只能在 iOS / iPadOS 上运行") }
}
#endif

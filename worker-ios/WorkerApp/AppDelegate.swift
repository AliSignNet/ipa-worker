import UIKit
import SwiftUI
import WorkerCore

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let runtime = WorkerRuntime()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: WorkerStatusView(runtime: runtime))
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}

import BackgroundTasks
import UIKit
import FugueExtensionShared

@MainActor
final class QuickActionAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        HomeActions.install(in: application)
        if let item = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem,
           let action = QuickEntryAction(shortcutType: item.type) {
            QuickEntryInbox.shared.enqueue(action)
        }
        // A previous installation may have left an app refresh request in the system queue.
        if let bundleID = Bundle.main.bundleIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: bundleID + ".persona-refresh")
        }
        return true
    }

    static func shortcut(_ action: QuickEntryAction) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(
            type: action.shortcutItemType,
            localizedTitle: action.title,
            localizedSubtitle: action.subtitle,
            icon: UIApplicationShortcutIcon(systemImageName: action.systemImage),
            userInfo: nil
        )
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let item = options.shortcutItem,
           let action = QuickEntryAction(shortcutType: item.type) {
            QuickEntryInbox.shared.enqueue(action)
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = QuickActionSceneDelegate.self
        return configuration
    }
}

@MainActor
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        if let action = QuickEntryAction(shortcutType: shortcutItem.type) {
            QuickEntryInbox.shared.enqueue(action)
            completionHandler(true)
        } else {
            completionHandler(false)
        }
    }
}

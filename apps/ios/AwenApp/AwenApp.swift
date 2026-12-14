import SwiftUI
import UIKit
import UserNotifications

final class AwenAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: AppStore?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor [weak self] in
            await self?.store?.registerAPNsToken(hex)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Simulator or push entitlement unavailable — non-fatal.
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .badge]
    }
}

@main
struct AwenApp: App {
    @UIApplicationDelegateAdaptor(AwenAppDelegate.self) private var delegate
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            Group {
                if store.isSignedIn {
                    WorkspaceSplitView()
                } else {
                    SignInView()
                }
            }
            .environment(store)
            .preferredColorScheme(.dark)
            .onAppear {
                delegate.store = store
                Task { await store.bootIfNeeded() }
            }
            .onOpenURL { url in
                Task { await store.handleCallbackURL(url) }
            }
        }
    }
}

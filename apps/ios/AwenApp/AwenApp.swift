import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
final class AwenAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: AppStore? {
        didSet {
            if let token = pendingAPNsToken, let store {
                pendingAPNsToken = nil
                Task { @MainActor in await store.registerAPNsToken(token) }
            }
            if let tap = pendingTap, let store {
                pendingTap = nil
                Task { @MainActor in await store.handleNotificationTap(workspaceId: tap.workspaceId, channelId: tap.channelId) }
            }
        }
    }
    private var pendingAPNsToken: String?
    private var pendingTap: (workspaceId: String?, channelId: String)?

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
            guard let self else { return }
            if let store = self.store {
                await store.registerAPNsToken(hex)
            } else {
                self.pendingAPNsToken = hex
            }
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("[APNs] Failed to register for remote notifications: \(error.localizedDescription)")
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let workspaceId = userInfo["workspace_id"] as? String
        let channelId = userInfo["channel_id"] as? String
        guard let channelId, !channelId.isEmpty else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor [weak self] in
            if let store = self?.store {
                await store.handleBackgroundPush(workspaceId: workspaceId, channelId: channelId)
                completionHandler(.newData)
            } else {
                completionHandler(.noData)
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let channelId = notification.request.content.userInfo["channel_id"] as? String
        let isViewingChannel = await MainActor.run {
            channelId != nil && self.store?.activeChannelId == channelId
        }
        return isViewingChannel ? [] : [.banner, .sound, .badge]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        guard let channelId = userInfo["channel_id"] as? String, !channelId.isEmpty else { return }
        let workspaceId = userInfo["workspace_id"] as? String
        await MainActor.run {
            if let store = self.store {
                Task { @MainActor in
                    await store.handleNotificationTap(workspaceId: workspaceId, channelId: channelId)
                }
            } else {
                self.pendingTap = (workspaceId, channelId)
            }
        }
    }
}
#elseif os(macOS)
final class AwenAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: AppStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor [weak self] in
            await self?.store?.registerAPNsToken(hex)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .badge]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        guard let channelId = userInfo["channel_id"] as? String, !channelId.isEmpty else { return }
        let workspaceId = userInfo["workspace_id"] as? String
        await MainActor.run {
            if let store = self.store {
                Task { @MainActor in
                    await store.handleNotificationTap(workspaceId: workspaceId, channelId: channelId)
                }
            }
        }
    }
}
#endif

@main
struct AwenApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AwenAppDelegate.self) private var delegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(AwenAppDelegate.self) private var delegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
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
                #if os(iOS) || os(macOS)
                delegate.store = store
                #endif
                Task { await store.bootIfNeeded() }
            }
            .onChange(of: scenePhase) { _, phase in
                #if os(iOS)
                switch phase {
                case .background:
                    Task { await store.handleEnterBackground() }
                case .active:
                    Task { await store.handleBecomeActive() }
                default:
                    break
                }
                #endif
            }
            .onOpenURL { url in
                Task { await store.handleCallbackURL(url) }
            }
        }
        .commands {
            AwenCommands(store: store)
        }
    }
}

struct AwenCommands: Commands {
    let store: AppStore

    var body: some Commands {
        CommandMenu("Navigate") {
            Button("Quick Switcher...") {
                Task { @MainActor in
                    store.quickSwitcherDMsOnly = false
                    store.showQuickSwitcher.toggle()
                }
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!store.isSignedIn)

            Button("Direct Messages...") {
                Task { @MainActor in
                    store.quickSwitcherDMsOnly = true
                    store.showQuickSwitcher = true
                }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn)

            Button("Search Messages...") {
                Task { @MainActor in store.showSearch.toggle() }
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(!store.isSignedIn)

            Button("New Channel...") {
                Task { @MainActor in store.showNewChannel = true }
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!store.isSignedIn)

            Divider()

            Button("Threads") {
                Task { @MainActor in
                    store.detailDestination = .threads
                    await store.loadThreads()
                }
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn)

            Button("Activity") {
                Task { @MainActor in
                    store.detailDestination = .activity
                    await store.loadActivity()
                }
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn)

            Button("Later") {
                Task { @MainActor in
                    store.detailDestination = .later
                    await store.loadBookmarks()
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn)

            Divider()

            Button("Previous Channel") {
                Task { @MainActor in await store.selectAdjacentChannel(delta: -1) }
            }
            .keyboardShortcut(.upArrow, modifiers: .option)
            .disabled(!store.isSignedIn)

            Button("Next Channel") {
                Task { @MainActor in await store.selectAdjacentChannel(delta: 1) }
            }
            .keyboardShortcut(.downArrow, modifiers: .option)
            .disabled(!store.isSignedIn)

            Button("Previous Unread Channel") {
                Task { @MainActor in await store.selectAdjacentChannel(delta: -1, unreadOnly: true) }
            }
            .keyboardShortcut(.upArrow, modifiers: [.option, .shift])
            .disabled(!store.isSignedIn)

            Button("Next Unread Channel") {
                Task { @MainActor in await store.selectAdjacentChannel(delta: 1, unreadOnly: true) }
            }
            .keyboardShortcut(.downArrow, modifiers: [.option, .shift])
            .disabled(!store.isSignedIn)

            Divider()

            Button("Mark Channel Read") {
                Task { @MainActor in await store.markActiveChannelRead() }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!store.isSignedIn)

            Button("Mark All Channels Read") {
                Task { @MainActor in await store.markAllChannelsRead() }
            }
            .keyboardShortcut(.escape, modifiers: .shift)
            .disabled(!store.isSignedIn)

            Divider()

            Button("Toggle Sidebar") {
                Task { @MainActor in store.toggleSidebar() }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn)

            Button(store.joinedJam != nil ? "Leave Sync" : "Start / Join Sync") {
                Task { @MainActor in await store.toggleJamInActiveChannel() }
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(!store.isSignedIn || store.activeChannel == nil)
        }

        CommandMenu("Workspaces") {
            ForEach(Array(store.workspaces.prefix(9).enumerated()), id: \.element.id) { idx, ws in
                Button(ws.name) {
                    Task { @MainActor in await store.switchWorkspace(index: idx) }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
            }
            Divider()
            Button("Status & Do Not Disturb") {
                Task { @MainActor in store.showStatusAndDND = true }
            }
            .disabled(!store.isSignedIn)

            Button("Reminders & Scheduled") {
                Task { @MainActor in
                    await store.refreshRemindersAndScheduled()
                    store.showRemindersAndScheduled = true
                }
            }
            .disabled(!store.isSignedIn)

            Button("Keyboard Shortcuts") {
                Task { @MainActor in store.showShortcuts.toggle() }
            }
            .keyboardShortcut("/", modifiers: .command)
        }
    }
}

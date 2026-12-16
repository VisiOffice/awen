import AwenKit
import SwiftUI

/// iPhone layout: a system tab bar (Liquid Glass on iOS 26+) so the main areas are
/// one tap away. Each tab has its own navigation stack; pushes come from
/// `AppStore.showDetail()`, so every existing "open a channel" path works unchanged.
struct PhoneTabView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var bindableStore = store
        TabView(selection: $bindableStore.phoneTab) {
            NavigationStack(path: $bindableStore.homePath) {
                PhoneHomeView()
                    .phoneRouteDestinations()
            }
            .jamCallBar()
            .tabItem { Label("Home", systemImage: "house") }
            .tag(PhoneTab.home)

            NavigationStack(path: $bindableStore.dmsPath) {
                SidebarList(scope: .dms)
                    .profileMenuToolbar()
                    .phoneRouteDestinations()
            }
            .jamCallBar()
            .tabItem { Label("DMs", systemImage: "bubble.left.and.bubble.right") }
            .badge(store.unreadDMCount)
            .tag(PhoneTab.dms)

            NavigationStack(path: $bindableStore.activityPath) {
                ActivityView()
                    .profileMenuToolbar()
                    .phoneRouteDestinations()
                    .refreshable { await store.loadActivity() }
                    .task { await store.loadActivity() }
            }
            .jamCallBar()
            .tabItem { Label("Activity", systemImage: "bell") }
            .tag(PhoneTab.activity)

            SearchSheetView(showsDoneButton: false)
                .jamCallBar()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(PhoneTab.search)
        }
    }
}

private struct PhoneRouteDestinations: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        content.navigationDestination(for: PhoneRoute.self) { route in
            switch route {
            case let .channel(id):
                ChannelTimelineView()
                    // The timeline shows the store's single active channel. Tabs keep
                    // separate stacks, so when you return to a tab whose channel isn't
                    // the active one, re-select it (without pushing again).
                    .onAppear { reselect(id) }
                    .onChange(of: store.phoneTab) { _, _ in reselect(id) }
            case .threads:
                ThreadsView()
                    .task { await store.loadThreads() }
            case .activity:
                ActivityView()
                    .task { await store.loadActivity() }
            case .later:
                LaterView()
                    .task { await store.loadBookmarks() }
            }
        }
    }

    private func reselect(_ id: String) {
        guard store.activeChannelId != id, isOnTopOfSelectedTab(id) else { return }
        Task { await store.selectChannel(id, navigate: false) }
    }

    private func isOnTopOfSelectedTab(_ id: String) -> Bool {
        let path: [PhoneRoute]
        switch store.phoneTab {
        case .home: path = store.homePath
        case .dms: path = store.dmsPath
        case .activity: path = store.activityPath
        case .search: return false
        }
        return path.last == .channel(id)
    }
}

extension View {
    func phoneRouteDestinations() -> some View {
        modifier(PhoneRouteDestinations())
    }
}

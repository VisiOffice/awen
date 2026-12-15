import AwenKit
import SwiftUI

struct WorkspaceSplitView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var bindableStore = store
        NavigationSplitView(columnVisibility: $bindableStore.sidebarVisibility) {
            List {
                // Workspace Switcher
                if let ws = store.activeWorkspace {
                    Section {
                        Menu {
                            ForEach(store.workspaces) { item in
                                Button {
                                    Task { await store.switchWorkspace(item) }
                                } label: {
                                    Label(item.name, systemImage: item.id == ws.id ? "checkmark" : "building.2")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                Task { await store.signOut() }
                            } label: {
                                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Text(String(ws.name.prefix(1)).uppercased())
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ws.name).font(.headline).foregroundStyle(.primary)
                                    Text(ws.role?.capitalized ?? "Workspace").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Channels
                Section("Channels") {
                    ForEach(store.channels.filter { !$0.isDM }) { ch in
                        channelRow(ch)
                    }
                }

                // Direct Messages
                let dms = store.channels.filter(\.isDM)
                if !dms.isEmpty {
                    Section("Direct Messages") {
                        ForEach(dms) { ch in
                            channelRow(ch)
                        }
                    }
                }

                // AI Agents
                let agents = store.actors.filter { $0.isAgent && !$0.isRevoked }
                if !agents.isEmpty {
                    Section("AI Agents") {
                        ForEach(agents) { agent in
                            Button {
                                Task { await store.openDM(with: agent) }
                            } label: {
                                Label(agent.displayName, systemImage: "cpu")
                            }
                        }
                    }
                }

                // People
                let humans = store.actors.filter { !$0.isAgent && !$0.isRevoked }
                if !humans.isEmpty {
                    Section("People") {
                        ForEach(humans) { person in
                            Button {
                                Task { await store.openDM(with: person) }
                            } label: {
                                HStack {
                                    Label(person.displayName, systemImage: "person.circle")
                                    Spacer()
                                    Text("@\(person.handle)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Awen")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        store.quickSwitcherDMsOnly = false
                        store.showQuickSwitcher = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    Button { store.showNewChannel = true } label: { Image(systemName: "plus") }
                    Button { store.showShortcuts = true } label: { Image(systemName: "keyboard") }
                }
            }
        } detail: {
            ChannelTimelineView()
        }
        .sheet(isPresented: $bindableStore.showQuickSwitcher) {
            QuickSwitcherSheetView(dmsOnly: store.quickSwitcherDMsOnly)
        }
        .sheet(isPresented: $bindableStore.showSearch) { SearchSheetView() }
        .sheet(isPresented: $bindableStore.showNewChannel) { NewChannelSheetView() }
        .sheet(isPresented: $bindableStore.showShortcuts) { ShortcutsSheetView() }
    }

    @ViewBuilder
    private func channelRow(_ ch: Channel) -> some View {
        let unread = store.unreadByChannel[ch.id] ?? 0
        let hasJam = store.activeJamByChannel[ch.id] != nil
        Button {
            Task { await store.selectChannel(ch.id) }
        } label: {
            HStack {
                Image(systemName: ch.isDM ? "bubble.left" : (ch.isPrivate ? "lock" : "number"))
                    .foregroundStyle(.secondary)
                Text(ch.name)
                    .fontWeight(ch.id == store.activeChannelId ? .semibold : .regular)
                    .foregroundStyle(.primary)
                Spacer()
                if hasJam {
                    Image(systemName: "waveform").foregroundStyle(.green)
                }
                if unread > 0 {
                    Text("\(unread)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.indigo, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
        }
        .listRowBackground(ch.id == store.activeChannelId ? Color.indigo.opacity(0.18) : nil)
    }
}

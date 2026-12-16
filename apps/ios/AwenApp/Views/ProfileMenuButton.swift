import AwenKit
import SwiftUI

/// Your avatar, with a presence dot, in the top bar of every iPhone tab. Tapping it
/// opens a native menu (Liquid Glass on iOS 26+) for status, pausing notifications,
/// switching workspace, and signing out.
struct ProfileMenuButton: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Menu {
            Section {
                Button {
                    store.showStatusAndDND = true
                } label: {
                    Text(displayName)
                    Text(statusLine)
                }
            }

            Section {
                Button {
                    store.showStatusAndDND = true
                } label: {
                    Label(hasStatus ? "Edit status…" : "Set a status…", systemImage: "face.smiling")
                }
                if hasStatus {
                    Button {
                        Task { await store.updateStatus(text: "", emoji: "") }
                    } label: {
                        Label("Clear status", systemImage: "xmark.circle")
                    }
                }
            }

            Section {
                if store.isDndActive {
                    Button {
                        Task { await store.setDndUntil(0) }
                    } label: {
                        Label("Resume notifications", systemImage: "bell")
                    }
                }
                Menu {
                    Button("For 30 minutes") { Task { await store.setDnd(minutes: 30) } }
                    Button("For 1 hour") { Task { await store.setDnd(minutes: 60) } }
                    Button("For 2 hours") { Task { await store.setDnd(minutes: 120) } }
                    Button("Until tomorrow") {
                        Task { await store.setDndUntil(Self.tomorrowMorning()) }
                    }
                } label: {
                    Label(store.isDndActive ? "Change pause" : "Pause notifications", systemImage: "bell.slash")
                }
            }

            if store.workspaces.count > 1 {
                Section {
                    Menu {
                        ForEach(store.workspaces) { ws in
                            Button {
                                Task { await store.switchWorkspace(ws) }
                            } label: {
                                if ws.id == store.activeWorkspace?.id {
                                    Label(ws.name, systemImage: "checkmark")
                                } else {
                                    Text(ws.name)
                                }
                            }
                        }
                    } label: {
                        Label("Switch workspace", systemImage: "building.2")
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    Task { await store.signOut() }
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } label: {
            avatar
        }
        .accessibilityLabel("You: \(displayName), \(statusLine)")
    }

    // MARK: Avatar

    private var avatar: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let urlString = store.me?.avatarUrl, let url = URL(string: urlString), url.scheme != nil {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        initialAvatar
                    }
                } else {
                    initialAvatar
                }
            }
            .frame(width: 30, height: 30)
            .clipShape(Circle())

            presenceBadge
                .offset(x: 2, y: 2)
        }
        .frame(width: 34, height: 34)
    }

    private var initialAvatar: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [Color(red: 0.39, green: 0.40, blue: 0.95), Color(red: 0.22, green: 0.74, blue: 0.97)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(String(displayName.prefix(1)).uppercased())
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
            )
    }

    @ViewBuilder
    private var presenceBadge: some View {
        if store.isDndActive {
            Image(systemName: "moon.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 13, height: 13)
                .background(Color.orange, in: Circle())
                .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5))
        } else {
            Circle()
                .fill(Color.green)
                .frame(width: 11, height: 11)
                .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5))
        }
    }

    // MARK: Text

    private var displayName: String {
        store.me?.displayName ?? "You"
    }

    private var hasStatus: Bool {
        !(store.me?.formattedStatus ?? "").isEmpty
    }

    private var statusLine: String {
        if store.isDndActive {
            let until = Date(timeIntervalSince1970: TimeInterval(store.dndUntil))
            return "Notifications paused until \(until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .shortened))"
        }
        if let status = store.me?.formattedStatus, !status.isEmpty {
            return status
        }
        return "Active"
    }

    /// 9:00 tomorrow, local time.
    static func tomorrowMorning() -> Int64 {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        let nine = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        return Int64(nine.timeIntervalSince1970)
    }
}

extension View {
    /// Adds the profile avatar menu to the top-trailing corner of a tab's root screen.
    func profileMenuToolbar() -> some View {
        toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                ProfileMenuButton()
            }
            #endif
        }
    }
}

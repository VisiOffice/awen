import AwenKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Human teammate profile sheet opened when tapping any author name or avatar
/// in a channel timeline, thread, DM header, or member list.
struct MemberProfileSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let member: Actor

    @State private var copiedHandle = false
    @State private var isOpeningDM = false

    private var liveActor: Actor {
        store.actorsById[member.id] ?? member
    }

    private var isMe: Bool {
        liveActor.id == store.me?.id
    }

    private var isOnline: Bool {
        store.isActorOnline(liveActor.id)
    }

    private var isDnd: Bool {
        if isMe { return store.isDndActive }
        return liveActor.isDndActive()
    }

    private var presenceLabel: String {
        if liveActor.isRevoked { return "Deactivated" }
        if isDnd { return "Do Not Disturb" }
        return isOnline ? "Active" : "Away"
    }

    private var presenceColor: Color {
        if liveActor.isRevoked { return AwenTheme.textMuted }
        if isDnd { return AwenTheme.amber }
        return isOnline ? AwenTheme.onlineGreen : AwenTheme.textMuted
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // Header: Large avatar + display name + handle + presence pill
                    VStack(spacing: 12) {
                        ActorAvatarView(
                            name: liveActor.displayName,
                            avatarUrl: liveActor.avatarUrl,
                            isAgent: liveActor.isAgent,
                            size: 80,
                            showPresence: !liveActor.isRevoked,
                            isOnline: isOnline,
                            isDnd: isDnd,
                            presenceBorderColor: AwenTheme.bgMain
                        )

                        VStack(spacing: 4) {
                            HStack(spacing: 6) {
                                Text(liveActor.displayName)
                                    .font(.title2.bold())
                                    .foregroundStyle(AwenTheme.textPrimary)
                                if isMe {
                                    Text("you")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AwenTheme.textSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(AwenTheme.bgCard, in: Capsule())
                                }
                            }

                            Text("@\(liveActor.handle)")
                                .font(.subheadline)
                                .foregroundStyle(AwenTheme.textSecondary)
                        }

                        HStack(spacing: 6) {
                            Circle()
                                .fill(presenceColor)
                                .frame(width: 8, height: 8)
                            Text(presenceLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AwenTheme.textSecondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(AwenTheme.bgSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(AwenTheme.border, lineWidth: 1))
                    }
                    .padding(.top, 8)

                    // Primary actions
                    HStack(spacing: 10) {
                        if isMe {
                            Button {
                                dismiss()
                                store.showStatusAndDND = true
                            } label: {
                                Label("Status & DND", systemImage: "face.smiling")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AwenTheme.accent)
                        } else if !liveActor.isRevoked {
                            Button {
                                isOpeningDM = true
                                Task {
                                    await store.openDM(with: liveActor)
                                    isOpeningDM = false
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    if isOpeningDM {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "bubble.left.fill")
                                    }
                                    Text("Message")
                                }
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AwenTheme.accent)
                            .disabled(isOpeningDM)
                        }

                        Button {
                            copyHandle()
                        } label: {
                            Label(copiedHandle ? "Copied" : "Copy @handle", systemImage: copiedHandle ? "checkmark" : "at")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AwenTheme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(AwenTheme.bgCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(AwenTheme.borderStrong, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    // Details card
                    VStack(alignment: .leading, spacing: 0) {
                        if !liveActor.formattedStatus.isEmpty {
                            infoRow(title: "Status", value: liveActor.formattedStatus)
                            Divider().overlay(AwenTheme.border)
                        }

                        if isDnd {
                            let untilUnix = isMe ? store.dndUntil : (liveActor.dndUntil ?? 0)
                            if untilUnix > 0 {
                                let untilDate = Date(timeIntervalSince1970: TimeInterval(untilUnix))
                                infoRow(
                                    title: "Notifications paused until",
                                    value: untilDate.formatted(
                                        date: Calendar.current.isDateInToday(untilDate) ? .omitted : .abbreviated,
                                        time: .shortened
                                    )
                                )
                                Divider().overlay(AwenTheme.border)
                            }
                        }

                        infoRow(title: "Handle", value: "@\(liveActor.handle)")

                        if liveActor.createdAt > 0 {
                            Divider().overlay(AwenTheme.border)
                            let joined = Date(timeIntervalSince1970: TimeInterval(liveActor.createdAt))
                            infoRow(title: "Joined", value: joined.formatted(date: .abbreviated, time: .omitted))
                        }
                    }
                    .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(AwenTheme.border, lineWidth: 1)
                    )
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .background(AwenTheme.bgMain.ignoresSafeArea())
            .navigationTitle("Profile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func infoRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(AwenTheme.textMuted)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(AwenTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func copyHandle() {
        let text = "@\(liveActor.handle)"
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        copiedHandle = true
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copiedHandle = false
        }
    }
}

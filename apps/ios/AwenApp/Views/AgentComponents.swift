import AwenKit
import SwiftUI

// MARK: - Badges & Attribution

struct AgentAIBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "cpu")
                .font(.system(size: 9, weight: .semibold))
            Text("AI")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.cyan.opacity(0.18), in: Capsule())
        .foregroundStyle(.cyan)
        .accessibilityLabel("AI agent")
    }
}

struct AgentPausedBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 9, weight: .semibold))
            Text("Paused")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.orange.opacity(0.18), in: Capsule())
        .foregroundStyle(.orange)
    }
}

struct MessageApprovalLabel: View {
    @Environment(AppStore.self) private var store
    let approval: MessageApproval

    var body: some View {
        let approverName = store.actorsById[approval.approvedBy]?.displayName ?? approval.approvedBy
        HStack(spacing: 4) {
            Image(systemName: "checkmark.seal.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(approval.edited ? "Approved by \(approverName) · edited" : "Approved by \(approverName)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Live Agent Status Bar

struct AgentLiveStatusBar: View {
    @Environment(AppStore.self) private var store
    let statuses: [AgentStatus]

    var body: some View {
        if !statuses.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(statuses) { status in
                    let name = store.actorsById[status.actorId]?.displayName ?? status.actorId
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(status.formattedLine(actorDisplayName: name))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
        }
    }
}

// MARK: - Agent Draft Card

struct AgentDraftCardView: View {
    @Environment(AppStore.self) private var store
    let draft: AgentDraft
    var showThreadLink: Bool = false
    var onInspectAgent: ((Actor) -> Void)?
    var onOpenThread: ((String) -> Void)?

    @State private var isEditing = false
    @State private var editedBody = ""
    @State private var busyAction: BusyAction?
    @State private var actionError: String?

    private enum BusyAction {
        case send
        case discard
    }

    private var agent: Actor? {
        store.actorsById[draft.agentActorId]
    }

    private var displayName: String {
        agent?.displayName ?? draft.agentActorId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    inspectAgent()
                } label: {
                    Circle()
                        .fill(Color.cyan.opacity(0.22))
                        .frame(width: 32, height: 32)
                        .overlay(
                            Image(systemName: "cpu")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.cyan)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect \(displayName)")

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Button {
                            inspectAgent()
                        } label: {
                            Text(displayName)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)

                        AgentAIBadge()

                        Text("Draft")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)

                        Spacer(minLength: 4)

                        if draft.createdAt > 0 {
                            Text(Date(timeIntervalSince1970: TimeInterval(draft.createdAt)), style: .time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Pending approval")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        if showThreadLink, let rootId = draft.normalizedThreadRootId, let onOpenThread {
                            Button {
                                onOpenThread(rootId)
                            } label: {
                                Label("In thread", systemImage: "bubble.right")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let actionError {
                Text(actionError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Edit draft message…", text: $editedBody, axis: .vertical)
                        .lineLimit(3 ... 10)
                        .padding(10)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        )

                    HStack(spacing: 8) {
                        Button {
                            let trimmed = editedBody.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            Task { await performSend(editedBody: trimmed == draft.body ? nil : trimmed) }
                        } label: {
                            if busyAction == .send {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark")
                                    Text("Save & Send")
                                }
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("AccentColor"))
                        .controlSize(.small)
                        .disabled(busyAction != nil || editedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Cancel") {
                            isEditing = false
                            editedBody = draft.body
                            actionError = nil
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .controlSize(.small)
                        .disabled(busyAction != nil)
                    }
                }
            } else {
                Text(.init(draft.body))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                if store.canResolveDrafts {
                    HStack(spacing: 8) {
                        Button {
                            Task { await performSend(editedBody: nil) }
                        } label: {
                            if busyAction == .send {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "paperplane.fill")
                                    Text("Send")
                                }
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("AccentColor"))
                        .controlSize(.small)
                        .disabled(busyAction != nil)

                        Button {
                            editedBody = draft.body
                            actionError = nil
                            isEditing = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pencil")
                                Text("Edit")
                            }
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .controlSize(.small)
                        .disabled(busyAction != nil)

                        Spacer()

                        Button(role: .destructive) {
                            Task { await performDiscard() }
                        } label: {
                            if busyAction == .discard {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "trash")
                                    Text("Discard")
                                }
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busyAction != nil)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .onAppear {
            editedBody = draft.body
        }
        .onChange(of: draft.body) { _, newBody in
            if !isEditing {
                editedBody = newBody
            }
        }
    }

    private func inspectAgent() {
        if let agent {
            if let onInspectAgent {
                onInspectAgent(agent)
            } else {
                store.inspectedAgent = agent
            }
        }
    }

    private func performSend(editedBody: String?) async {
        actionError = nil
        busyAction = .send
        defer { busyAction = nil }
        do {
            _ = try await store.sendDraft(draftId: draft.id, editedBody: editedBody)
            isEditing = false
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func performDiscard() async {
        actionError = nil
        busyAction = .discard
        defer { busyAction = nil }
        do {
            try await store.discardDraft(draftId: draft.id)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Mention Autocomplete Bar

struct MentionAutocompleteBar: View {
    @Environment(AppStore.self) private var store
    @Binding var text: String

    private var activeMentionRange: (range: Range<String.Index>, query: String)? {
        guard let atIdx = text.lastIndex(of: "@") else { return nil }
        if atIdx > text.startIndex {
            let before = text[text.index(before: atIdx)]
            if !before.isWhitespace && !before.isNewline {
                return nil
            }
        }
        let afterAt = text.index(after: atIdx)
        let tail = text[afterAt...]
        if tail.contains(where: { $0.isWhitespace || $0.isNewline }) {
            return nil
        }
        return (atIdx ..< text.endIndex, String(tail).lowercased())
    }

    private var suggestions: [Actor] {
        guard let (_, query) = activeMentionRange else { return [] }
        return store.actors
            .filter { actor in
                guard !actor.isRevoked else { return false }
                if query.isEmpty { return true }
                return actor.handle.lowercased().contains(query)
                    || actor.displayName.lowercased().contains(query)
            }
            .sorted { a, b in
                if a.isAgent != b.isAgent { return a.isAgent }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }
            .prefix(5)
            .map { $0 }
    }

    var body: some View {
        if let match = activeMentionRange, !suggestions.isEmpty {
            VStack(spacing: 0) {
                ForEach(suggestions) { actor in
                    Button {
                        text.replaceSubrange(match.range, with: "@\(actor.handle) ")
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: actor.isAgent ? "cpu" : "person.circle.fill")
                                .font(.body)
                                .foregroundStyle(actor.isAgent ? .cyan : .secondary)
                                .frame(width: 22)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(actor.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if actor.isAgent {
                                        AgentAIBadge()
                                    }
                                    if actor.isAgent && store.isAgentPaused(actor.id) {
                                        AgentPausedBadge()
                                    }
                                    Text("@\(actor.handle)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if actor.isAgent,
                                   let summary = store.agentProfilesById[actor.id]?.roleSummary,
                                   !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if actor.id != suggestions.last?.id {
                        Divider()
                            .padding(.leading, 46)
                    }
                }
            }
            .background(.regularMaterial)
            .overlay(alignment: .top) {
                Divider()
            }
        }
    }
}

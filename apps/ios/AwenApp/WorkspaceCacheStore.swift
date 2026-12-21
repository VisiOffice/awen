import AwenKit
import Foundation

/// An outgoing message waiting for connectivity or manual retry.
struct QueuedOutgoingMessage: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let workspaceId: String
    let channelId: String
    let threadRootId: String?
    let alsoSendToChannel: Bool
    var internalNote: Bool? = nil
    let body: String
    let attachmentIds: [String]
    let createdAt: Int64
    var isFailed: Bool
    var lastError: String?
}

/// Persisted snapshot of a workspace so cold launches render immediately without
/// waiting on the network.
struct CachedWorkspaceSnapshot: Codable, Sendable {
    let workspace: Workspace
    let workspaces: [Workspace]
    let me: Actor?
    let actors: [Actor]
    let channels: [Channel]
    let starredChannelIDs: [String]
    let unreadByChannel: [String: Int]
    let customEmoji: [CustomEmoji]
    let messagesByChannel: [String: [Message]]
    let savedAt: Int64
}

/// Lightweight atomic JSON disk cache under `Caches/AwenCache/` + UserDefaults draft store.
enum WorkspaceCacheStore {
    private static let ioQueue = DispatchQueue(label: "app.visioffice.awen.cache", qos: .utility)
    private static let maxMessagesPerChannel = 80
    private static let channelDraftsKey = "awen.ios.channelDrafts.v1"
    private static let threadDraftsKey = "awen.ios.threadDrafts.v1"

    private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AwenCache", isDirectory: true)
    }

    private static func snapshotURL(for workspaceId: String) -> URL {
        let safe = workspaceId.replacingOccurrences(of: "/", with: "_")
        return cacheDirectory.appendingPathComponent("ws_\(safe).json")
    }

    private static var lastWorkspaceURL: URL {
        cacheDirectory.appendingPathComponent("last_workspace_id.txt")
    }

    private static var outgoingQueueURL: URL {
        cacheDirectory.appendingPathComponent("outgoing_queue.json")
    }

    // MARK: Workspace Snapshots

    static func loadSnapshot(workspaceId: String?) -> CachedWorkspaceSnapshot? {
        let targetId: String?
        if let workspaceId, !workspaceId.isEmpty {
            targetId = workspaceId
        } else {
            targetId = try? String(contentsOf: lastWorkspaceURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let targetId, !targetId.isEmpty else { return nil }
        guard let data = try? Data(contentsOf: snapshotURL(for: targetId)) else { return nil }
        return try? JSONDecoder().decode(CachedWorkspaceSnapshot.self, from: data)
    }

    static func saveSnapshot(
        workspace: Workspace,
        workspaces: [Workspace],
        me: Actor?,
        actors: [Actor],
        channels: [Channel],
        starredChannelIDs: Set<String>,
        unreadByChannel: [String: Int],
        customEmoji: [CustomEmoji],
        messagesByChannel: [String: [Message]]
    ) {
        var trimmedMessages: [String: [Message]] = [:]
        trimmedMessages.reserveCapacity(messagesByChannel.count)
        for (cid, msgs) in messagesByChannel {
            if msgs.count > maxMessagesPerChannel {
                trimmedMessages[cid] = Array(msgs.suffix(maxMessagesPerChannel))
            } else {
                trimmedMessages[cid] = msgs
            }
        }

        let snapshot = CachedWorkspaceSnapshot(
            workspace: workspace,
            workspaces: workspaces,
            me: me,
            actors: actors,
            channels: channels,
            starredChannelIDs: Array(starredChannelIDs),
            unreadByChannel: unreadByChannel,
            customEmoji: customEmoji,
            messagesByChannel: trimmedMessages,
            savedAt: Int64(Date().timeIntervalSince1970)
        )

        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: snapshotURL(for: workspace.id), options: .atomic)
                try workspace.id.data(using: .utf8)?.write(to: lastWorkspaceURL, options: .atomic)
            } catch {
                // Non-fatal cache write failure
            }
        }
    }

    // MARK: Offline Outgoing Queue

    static func loadOutgoingQueue() -> [QueuedOutgoingMessage] {
        guard let data = try? Data(contentsOf: outgoingQueueURL) else { return [] }
        return (try? JSONDecoder().decode([QueuedOutgoingMessage].self, from: data)) ?? []
    }

    static func saveOutgoingQueue(_ queue: [QueuedOutgoingMessage]) {
        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(queue)
                try data.write(to: outgoingQueueURL, options: .atomic)
            } catch {
                // Non-fatal
            }
        }
    }

    // MARK: Per-Channel & Per-Thread Drafts

    static func loadChannelDrafts() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: channelDraftsKey) as? [String: String] ?? [:]
    }

    static func saveChannelDrafts(_ drafts: [String: String]) {
        let nonEmpty = drafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        UserDefaults.standard.set(nonEmpty, forKey: channelDraftsKey)
    }

    static func loadThreadDrafts() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: threadDraftsKey) as? [String: String] ?? [:]
    }

    static func saveThreadDrafts(_ drafts: [String: String]) {
        let nonEmpty = drafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        UserDefaults.standard.set(nonEmpty, forKey: threadDraftsKey)
    }

    // MARK: Wipe on Sign-Out

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: channelDraftsKey)
        UserDefaults.standard.removeObject(forKey: threadDraftsKey)
        ioQueue.async {
            try? FileManager.default.removeItem(at: cacheDirectory)
        }
    }
}

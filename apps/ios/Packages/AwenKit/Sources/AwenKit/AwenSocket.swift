#if !os(Linux)
import Foundation

public enum AwenSocketStatus: String, Sendable {
    case disconnected
    case connecting
    case connected
}

public actor AwenSocket {
    private let baseURL: URL
    private let token: String
    private let workspaceId: String
    private let session: URLSession
    private let decoder = JSONDecoder()

    private var task: URLSessionWebSocketTask?
    private var subscribedChannels: Set<String> = []
    private var shouldRun = false
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    private var onFrame: (@Sendable (WsServerFrame) -> Void)?
    private var onStatus: (@Sendable (AwenSocketStatus) -> Void)?

    public init(baseURL: URL, token: String, workspaceId: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.workspaceId = workspaceId
        self.session = session
    }

    public func connect(
        onStatus: @escaping @Sendable (AwenSocketStatus) -> Void,
        onFrame: @escaping @Sendable (WsServerFrame) -> Void
    ) {
        self.onStatus = onStatus
        self.onFrame = onFrame
        self.shouldRun = true
        startConnection(backoffSeconds: 1.0)
    }

    public func subscribe(_ channelIds: [String]) {
        for id in channelIds { subscribedChannels.insert(id) }
        sendJSON(["op": "subscribe", "channel_ids": Array(subscribedChannels)])
    }

    public func sendTyping(channelId: String, threadRootId: String? = nil, label: String? = nil) {
        var payload: [String: Any] = ["op": "typing", "channel_id": channelId]
        if let threadRootId, !threadRootId.isEmpty {
            payload["thread_root_id"] = threadRootId
        }
        if let label, !label.isEmpty {
            payload["label"] = label
        }
        sendJSON(payload)
    }

    public func disconnect() {
        shouldRun = false
        receiveTask?.cancel()
        pingTask?.cancel()
        receiveTask = nil
        pingTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        onStatus?(.disconnected)
    }

    private func startConnection(backoffSeconds: Double) {
        guard shouldRun else { return }
        onStatus?(.connecting)

        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/ws"), resolvingAgainstBaseURL: false)
        comps?.scheme = (baseURL.scheme == "http") ? "ws" : "wss"
        comps?.queryItems = [URLQueryItem(name: "workspace_id", value: workspaceId)]
        guard let wsURL = comps?.url else {
            onStatus?(.disconnected)
            return
        }

        var req = URLRequest(url: wsURL)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let wsTask = session.webSocketTask(with: req)
        self.task = wsTask
        wsTask.resume()

        onStatus?(.connected)
        if !subscribedChannels.isEmpty {
            sendJSON(["op": "subscribe", "channel_ids": Array(subscribedChannels)])
        }

        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                await self?.sendJSON(["op": "ping"])
            }
        }

        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(wsTask: wsTask, backoffSeconds: backoffSeconds)
        }
    }

    private func receiveLoop(wsTask: URLSessionWebSocketTask, backoffSeconds: Double) async {
        while shouldRun && !Task.isCancelled {
            do {
                let message = try await wsTask.receive()
                let data: Data?
                switch message {
                case let .string(text): data = text.data(using: .utf8)
                case let .data(raw): data = raw
                @unknown default: data = nil
                }
                if let data, let frame = try? decoder.decode(WsServerFrame.self, from: data) {
                    onFrame?(frame)
                }
            } catch {
                break
            }
        }
        guard shouldRun else { return }
        onStatus?(.disconnected)
        let delay = min(backoffSeconds, 15.0)
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        if shouldRun {
            startConnection(backoffSeconds: min(delay * 1.8, 15.0))
        }
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }
}
#endif

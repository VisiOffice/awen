import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AwenAPIError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpError(status: Int, message: String)
    case uploadFailed(status: Int)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid server URL"
        case let .httpError(status, message): return "HTTP \(status): \(message)"
        case let .uploadFailed(status): return "Object storage upload failed (HTTP \(status))"
        case let .decodingFailed(msg): return "Decode error: \(msg)"
        }
    }
}

private struct ErrorEnvelope: Decodable {
    let error: String?
}

public final class AwenClient: @unchecked Sendable {
    public let baseURL: URL
    public let token: String
    public var workspaceId: String?
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(baseURL: URL, token: String, workspaceId: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.workspaceId = workspaceId
        self.session = session
    }

    public static func nativeLoginURL(baseURL: URL, callbackScheme: String = "awen://auth/callback") -> URL? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("auth/login"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "native"),
            URLQueryItem(name: "redirect_uri", value: callbackScheme),
        ]
        return comps?.url
    }

    public func exchangeNativeCode(
        code: String,
        platform: String = "ios",
        label: String = "iOS"
    ) async throws -> NativeExchangeResponse {
        struct Body: Encodable {
            let code: String
            let platform: String
            let label: String
        }
        return try await request(
            method: "POST",
            path: "/auth/native/exchange",
            body: Body(code: code, platform: platform, label: label),
            authenticated: false
        )
    }

    public func health() async throws -> HealthResponse {
        try await request(method: "GET", path: "/v1/health", authenticated: false)
    }

    public func getMe(workspaceId: String? = nil) async throws -> MeResponse {
        try await request(method: "GET", path: "/v1/me", workspaceOverride: workspaceId)
    }

    public func listWorkspaces() async throws -> [Workspace] {
        struct Resp: Decodable { let workspaces: [Workspace] }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces")
        return res.workspaces
    }

    public func listActors(workspaceId: String) async throws -> [Actor] {
        struct Resp: Decodable { let actors: [Actor] }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces/\(workspaceId)/actors", workspaceOverride: workspaceId)
        return res.actors
    }

    public func listChannels(workspaceId: String) async throws -> [Channel] {
        struct Resp: Decodable { let channels: [Channel] }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces/\(workspaceId)/channels", workspaceOverride: workspaceId)
        return res.channels
    }

    public func createChannel(workspaceId: String, name: String, kind: String = "public", topic: String = "") async throws -> Channel {
        struct Body: Encodable { let name, kind, topic: String }
        return try await request(
            method: "POST",
            path: "/v1/workspaces/\(workspaceId)/channels",
            body: Body(name: name, kind: kind, topic: topic),
            workspaceOverride: workspaceId
        )
    }

    public func updateChannel(channelId: String, name: String? = nil, topic: String? = nil, archived: Bool? = nil) async throws -> Channel {
        struct Body: Encodable {
            let name: String?
            let topic: String?
            let archived: Bool?
        }
        return try await request(
            method: "PATCH",
            path: "/v1/channels/\(channelId)",
            body: Body(name: name, topic: topic, archived: archived)
        )
    }

    public func createOrGetDM(workspaceId: String, participantActorIds: [String]) async throws -> Channel {
        struct Body: Encodable {
            let participantActorIds: [String]
            enum CodingKeys: String, CodingKey { case participantActorIds = "participant_actor_ids" }
        }
        return try await request(
            method: "POST",
            path: "/v1/workspaces/\(workspaceId)/dms",
            body: Body(participantActorIds: participantActorIds),
            workspaceOverride: workspaceId
        )
    }

    public func listMessages(channelId: String, threadRootId: String? = nil, limit: Int = 100) async throws -> [Message] {
        struct Resp: Decodable { let messages: [Message] }
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let root = threadRootId, !root.isEmpty {
            query.append(URLQueryItem(name: "thread_root_id", value: root))
        }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/messages", query: query)
        return res.messages
    }

    public func postMessage(
        channelId: String,
        body: String,
        threadRootId: String = "",
        attachmentIds: [String] = []
    ) async throws -> Message {
        struct Body: Encodable {
            let body: String
            let threadRootId: String
            let clientNonce: String
            let attachmentIds: [String]
            enum CodingKeys: String, CodingKey {
                case body
                case threadRootId = "thread_root_id"
                case clientNonce = "client_nonce"
                case attachmentIds = "attachment_ids"
            }
        }
        let nonce = "ios_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8))"
        return try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/messages",
            body: Body(body: body, threadRootId: threadRootId, clientNonce: nonce, attachmentIds: attachmentIds)
        )
    }

    public func editMessage(messageId: String, body: String) async throws -> Message {
        struct Body: Encodable { let body: String }
        return try await request(method: "PATCH", path: "/v1/messages/\(messageId)", body: Body(body: body))
    }

    public func deleteMessage(messageId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/messages/\(messageId)")
    }

    public func addReaction(messageId: String, emoji: String) async throws -> Reaction {
        struct Body: Encodable { let emoji: String }
        return try await request(method: "POST", path: "/v1/messages/\(messageId)/reactions", body: Body(emoji: emoji))
    }

    public func removeReaction(messageId: String, emoji: String) async throws {
        struct Ignored: Decodable {}
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? emoji
        let _: Ignored = try await request(method: "DELETE", path: "/v1/messages/\(messageId)/reactions/\(encoded)")
    }

    public func markRead(channelId: String, lastReadSeq: Int64) async throws {
        struct Body: Encodable {
            let lastReadSeq: Int64
            let manualUnread: Bool
            enum CodingKeys: String, CodingKey {
                case lastReadSeq = "last_read_seq"
                case manualUnread = "manual_unread"
            }
        }
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/read",
            body: Body(lastReadSeq: lastReadSeq, manualUnread: false)
        )
    }

    public func sendTyping(channelId: String) async throws {
        struct Empty: Encodable {}
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "POST", path: "/v1/channels/\(channelId)/typing", body: Empty())
    }

    public func search(workspaceId: String, query: String) async throws -> [SearchHit] {
        struct Resp: Decodable { let hits: [SearchHit] }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/search",
            query: [URLQueryItem(name: "q", value: query)],
            workspaceOverride: workspaceId
        )
        return res.hits
    }

    public func uploadFile(
        channelId: String,
        filename: String,
        mimeType: String,
        data: Data
    ) async throws -> UploadResponse {
        struct Body: Encodable {
            let filename: String
            let mimeType: String
            let byteSize: Int64
            enum CodingKeys: String, CodingKey {
                case filename
                case mimeType = "mime_type"
                case byteSize = "byte_size"
            }
        }
        let presigned: UploadResponse = try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/uploads",
            body: Body(filename: filename, mimeType: mimeType, byteSize: Int64(data.count))
        )
        guard let putURL = URL(string: presigned.uploadUrl) else {
            throw AwenAPIError.invalidURL
        }
        var putReq = URLRequest(url: putURL)
        putReq.httpMethod = "PUT"
        putReq.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await performUpload(putReq, from: data)
        if let http = resp as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw AwenAPIError.uploadFailed(status: http.statusCode)
        }
        return presigned
    }

    public func getActiveJam(channelId: String) async throws -> ActiveJamResponse {
        try await request(method: "GET", path: "/v1/channels/\(channelId)/jams")
    }

    public func startOrJoinJam(channelId: String, title: String = "") async throws -> JamJoinResponse {
        struct Body: Encodable { let title: String }
        return try await request(method: "POST", path: "/v1/channels/\(channelId)/jams", body: Body(title: title))
    }

    public func endJam(jamId: String) async throws -> Jam {
        struct Empty: Encodable {}
        return try await request(method: "POST", path: "/v1/jams/\(jamId)/end", body: Empty())
    }

    public func listJamTranscripts(jamId: String) async throws -> [JamTranscript] {
        struct Resp: Decodable { let transcripts: [JamTranscript] }
        let res: Resp = try await request(method: "GET", path: "/v1/jams/\(jamId)/transcripts")
        return res.transcripts
    }

    public func registerPushDevice(platform: String = "apns", deviceToken: String, blindWake: Bool = true) async throws -> PushDevice {
        struct Body: Encodable {
            let platform: String
            let deviceToken: String
            let blindWake: Bool
            enum CodingKeys: String, CodingKey {
                case platform
                case deviceToken = "device_token"
                case blindWake = "blind_wake"
            }
        }
        return try await request(
            method: "POST",
            path: "/v1/me/push-devices",
            body: Body(platform: platform, deviceToken: deviceToken, blindWake: blindWake)
        )
    }

    public func deletePushDevice(deviceId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/me/push-devices/\(deviceId)")
    }

    // MARK: - Core Request Helper

    private func request<T: Decodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        workspaceOverride: String? = nil,
        authenticated: Bool = true
    ) async throws -> T {
        let req = try buildRequest(method: method, path: path, query: query, bodyData: nil, workspaceOverride: workspaceOverride, authenticated: authenticated)
        return try await execute(req)
    }

    private func request<T: Decodable, B: Encodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: B,
        workspaceOverride: String? = nil,
        authenticated: Bool = true
    ) async throws -> T {
        let data = try encoder.encode(body)
        let req = try buildRequest(method: method, path: path, query: query, bodyData: data, workspaceOverride: workspaceOverride, authenticated: authenticated)
        return try await execute(req)
    }

    private func buildRequest(
        method: String,
        path: String,
        query: [URLQueryItem],
        bodyData: Data?,
        workspaceOverride: String?,
        authenticated: Bool
    ) throws -> URLRequest {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var comps = URLComponents(url: baseURL.appendingPathComponent(trimmed), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            comps?.queryItems = query
        }
        guard let url = comps?.url else { throw AwenAPIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated && !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let ws = workspaceOverride ?? workspaceId, !ws.isEmpty {
            req.setValue(ws, forHTTPHeaderField: "X-Awen-Workspace")
        }
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func performData(_ req: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: req) { data, resp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let resp {
                    cont.resume(returning: (data ?? Data(), resp))
                } else {
                    cont.resume(throwing: AwenAPIError.httpError(status: 0, message: "No HTTP response"))
                }
            }
            task.resume()
        }
    }

    private func performUpload(_ req: URLRequest, from bodyData: Data) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.uploadTask(with: req, from: bodyData) { data, resp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let resp {
                    cont.resume(returning: (data ?? Data(), resp))
                } else {
                    cont.resume(throwing: AwenAPIError.httpError(status: 0, message: "No HTTP response"))
                }
            }
            task.resume()
        }
    }

    private func execute<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, resp) = try await performData(req)
        guard let http = resp as? HTTPURLResponse else {
            throw AwenAPIError.httpError(status: 0, message: "No HTTP response")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let env = try? decoder.decode(ErrorEnvelope.self, from: data)
            let msg = env?.error ?? String(data: data, encoding: .utf8) ?? "Request failed"
            throw AwenAPIError.httpError(status: http.statusCode, message: msg)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw AwenAPIError.decodingFailed(error.localizedDescription)
        }
    }
}

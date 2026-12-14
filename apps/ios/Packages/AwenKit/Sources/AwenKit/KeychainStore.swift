import Foundation
#if canImport(Security)
import Security
#endif

public struct StoredSession: Codable, Sendable {
    public let serverURL: String
    public let deviceToken: String
    public let deviceTokenId: String?
    public let activeWorkspaceId: String?

    public init(serverURL: String, deviceToken: String, deviceTokenId: String? = nil, activeWorkspaceId: String? = nil) {
        self.serverURL = serverURL
        self.deviceToken = deviceToken
        self.deviceTokenId = deviceTokenId
        self.activeWorkspaceId = activeWorkspaceId
    }
}

public enum KeychainStore {
    private static let service = "app.visioffice.awen"
    private static let account = "device-session-v1"

    public static func load() -> StoredSession? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
        #else
        return nil
        #endif
    }

    public static func save(_ session: StoredSession) {
        #if canImport(Security)
        guard let data = try? JSONEncoder().encode(session) else { return }
        delete()
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemAdd(attrs as CFDictionary, nil)
        #endif
    }

    public static func delete() {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }
}

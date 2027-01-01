import Foundation
import Security

/// Keeps the session between launches.
public protocol TokenStore: Sendable {
    func load() -> Data?
    /// Nil removes what is stored.
    func save(_ data: Data?) throws
}

/// Stores the session in the keychain. It never leaves this device, not even in backups.
public struct KeychainTokenStore: TokenStore {
    private let service: String

    /// Sessions belong to one server, so each server gets its own entry.
    public init(serverURL: URL) {
        service = "BankingClient.session.\(serverURL.absoluteString)"
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "session"]
    }

    public func load() -> Data? {
        var result: CFTypeRef?
        let query = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    public func save(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
            return
        }
        let values: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "The session could not be saved on this device (\(status))." }
}

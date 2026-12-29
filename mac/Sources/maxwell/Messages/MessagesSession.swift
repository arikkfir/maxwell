import Foundation
import Security

/// MessagesSession keeps the session of the pairing with Google Messages in the Keychain: whoever has it reads and sends
/// the owner's messages.
enum MessagesSession {
    private static let itemQuery: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "Maxwell Messages", kSecAttrAccount: "Google Messages session",
    ]

    /// KeychainError is what the Keychain says went wrong.
    struct KeychainError: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            "The Keychain refused: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")"
        }
    }

    /// Answers the session, or nil if no Pixel was paired. macOS may first ask the owner to allow it.
    static func read() throws -> String? {
        var item: CFTypeRef?
        let query = itemQuery.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ session: String) throws {
        let value: [CFString: Any] = [kSecValueData: Data(session.utf8)]
        var status = SecItemUpdate(itemQuery as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(itemQuery.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func delete() throws {
        let status = SecItemDelete(itemQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

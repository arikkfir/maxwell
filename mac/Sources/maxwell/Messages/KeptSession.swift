import Foundation
import Security

/// KeptSession is a session that Maxwell keeps in the Keychain, so that the owner signs in once.
struct KeptSession {
    /// The pairing with Google Messages. Whoever has it reads and sends the owner's messages.
    static let phone = KeptSession(accountName: "Google Messages session")
    /// This Mac's place at the relay. Whoever has it answers the owner's agents.
    static let agents = KeptSession(accountName: "Agents session")

    private let accountName: String

    private init(accountName: String) {
        self.accountName = accountName
    }

    private var itemQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Maxwell Messages", kSecAttrAccount: accountName]
    }

    /// KeychainError is what the Keychain says went wrong.
    struct KeychainError: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            "The Keychain refused: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")"
        }
    }

    /// Answers the session, or nil if there is none. macOS may first ask the owner to allow it.
    func read() throws -> String? {
        var item: CFTypeRef?
        let query = itemQuery.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    func save(_ session: String) throws {
        let value: [CFString: Any] = [kSecValueData: Data(session.utf8)]
        var status = SecItemUpdate(itemQuery as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(itemQuery.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete() throws {
        let status = SecItemDelete(itemQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

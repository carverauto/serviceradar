import Foundation
import Security
import ServiceRadarCore

/// The tokens of one installation as one Keychain item. It is readable after the first unlock,
/// never leaves this device, and is not in backups.
struct KeychainTokenStore: TokenStore {
    struct Failure: Error {
        let status: OSStatus
    }

    let id: UUID

    private static var allItems: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.serviceradar.mobile.tokens"]
    }

    private var item: [CFString: Any] {
        Self.allItems.merging([kSecAttrAccount: id.uuidString]) { _, new in new }
    }

    func load() throws -> TokenPair? {
        var query = item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        // Contents that cannot be understood now never will be, so they count as none.
        return (result as? Data).flatMap { try? JSONDecoder().decode(TokenPair.self, from: $0) }
    }

    func save(_ tokens: TokenPair) throws {
        let content: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode(tokens),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(item as CFDictionary, content as CFDictionary)
        if status == errSecItemNotFound {
            var added = item.merging(content) { _, new in new }
            added[kSecAttrSynchronizable] = false
            status = SecItemAdd(added as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func clear() throws { try Self.delete(item) }

    static func deleteAll() throws { try delete(allItems) }

    private static func delete(_ query: [CFString: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

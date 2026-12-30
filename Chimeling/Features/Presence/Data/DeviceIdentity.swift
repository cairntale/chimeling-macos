import Foundation
import Security

enum DeviceIdentity {
    struct Failure: Error {
        var status: OSStatus
    }

    private static let legacyAccount = "device_id"
    private static var remembered: (account: String, id: String)?

    private static func account(for userID: String) -> String {
        "\(legacyAccount):\(userID)"
    }

    static func load(for userID: String) throws -> String? {
        let account = account(for: userID)
        if let remembered, remembered.account == account {
            return remembered.id
        }
        if let id = try read(account) {
            remembered = (account, id)
            return id
        }

        // Adopt the legacy item locally. Normal device requests handle an ownership mismatch.
        guard let id = try read(legacyAccount) else { return nil }
        let update = [kSecAttrAccount as String: account]
        let status = SecItemUpdate(baseQuery(legacyAccount) as CFDictionary, update as CFDictionary)
        guard status == errSecSuccess else { throw Failure(status: status) }
        try verify(id, account: account)
        return id
    }

    static func save(_ id: String, for userID: String) throws {
        let account = account(for: userID)
        if try read(account) == id {
            remembered = (account, id)
            return
        }

        let data = Data(id.utf8)

        var query = baseQuery(account)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let added = SecItemAdd(query as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw Failure(status: added)
            }
        default:
            throw Failure(status: status)
        }

        try verify(id, account: account)
    }

    private static func verify(_ id: String, account: String) throws {
        remembered = nil
        guard try read(account) == id else {
            throw Failure(status: errSecInternalError)
        }
        remembered = (account, id)
    }

    static func delete(for userID: String) throws {
        let account = account(for: userID)
        if remembered?.account == account { remembered = nil }
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure(status: status)
        }
    }

    private static func read(_ account: String) throws -> String? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let id = String(data: data, encoding: .utf8),
                  !id.isEmpty
            else {
                throw Failure(status: errSecDecode)
            }
            return id
        case errSecItemNotFound:
            return nil
        default:
            throw Failure(status: status)
        }
    }

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "com.cairntale.Chimeling",
            kSecAttrAccount as String: account,
        ]
    }
}

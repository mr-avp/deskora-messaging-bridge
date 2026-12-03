import Foundation
import Security

protocol SecretStore {
    func read(account: String) throws -> Data?
    func save(_ data: Data, account: String) throws
    func forget(account: String) throws
}

struct KeychainSecretStore: SecretStore {
    private let service = "local.messaging-bridge"

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func read(account: String) throws -> Data? {
        var request = query(account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw RelayError.storage }
        return data
    }

    func save(_ data: Data, account: String) throws {
        let request = query(account: account)
        var item = request
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // Replace the value in place. A failed update leaves the old item intact.
            let update = [kSecValueData as String: data]
            status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        }
        guard status == errSecSuccess else { throw RelayError.storage }
    }

    func forget(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RelayError.storage }
    }
}

struct RememberedCredential<Value: Codable> {
    let store: SecretStore?
    let account: String
    private(set) var isSaved = false
    private(set) var error: String?

    func read() throws -> Value? {
        guard let data = try store?.read(account: account) else { return nil }
        return try JSONDecoder().decode(Value.self, from: data)
    }

    mutating func restore() -> Value? {
        do {
            let value = try read()
            isSaved = value != nil
            error = nil
            return value
        } catch {
            self.error = L10n.text("could_not_read_credentials_from_keychain")
            return nil
        }
    }

    @discardableResult
    mutating func save(_ value: Value) -> Bool {
        do {
            guard let store else { throw RelayError.storage }
            try store.save(JSONEncoder().encode(value), account: account)
            isSaved = true
            error = nil
            return true
        } catch {
            self.error = L10n.text("could_not_save_credentials_to_keychain")
            return false
        }
    }

    @discardableResult
    mutating func forget() -> Bool {
        do {
            guard let store else { throw RelayError.storage }
            try store.forget(account: account)
            isSaved = false
            error = nil
            return true
        } catch {
            self.error = L10n.text("could_not_remove_credentials_from_keychain")
            return false
        }
    }
}

/// One-way migration for releases that previously saved a bot token in preferences.
/// Only the running app uses this adapter, and it clears preferences after a Keychain write.
struct BotTokenStore: SecretStore {
    let keychain: SecretStore
    let defaults: UserDefaults
    let legacyDefaults: UserDefaults?
    private let tokenKey = "local.messaging-bridge.telegram-token"
    private let legacyKey = "local.family-relay.telegram-token"

    func read(account: String) throws -> Data? {
        if let saved = try keychain.read(account: account) {
            clearLegacy()
            return saved
        }
        let candidates = [defaults.string(forKey: tokenKey), defaults.string(forKey: legacyKey),
                          legacyDefaults?.string(forKey: legacyKey)]
        guard let token = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        let data = try JSONEncoder().encode(token)
        try save(data, account: account)
        return data
    }

    func save(_ data: Data, account: String) throws {
        try keychain.save(data, account: account)
        clearLegacy()
    }

    func forget(account: String) throws {
        // Remove a legacy copy first so a later restore cannot recreate a forgotten item.
        clearLegacy()
        try keychain.forget(account: account)
    }

    private func clearLegacy() {
        defaults.removeObject(forKey: tokenKey)
        defaults.removeObject(forKey: legacyKey)
        legacyDefaults?.removeObject(forKey: legacyKey)
    }
}

enum RelayError: Error { case storage, network, api, uncertain, configuration }

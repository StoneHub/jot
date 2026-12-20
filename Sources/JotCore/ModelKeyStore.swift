import Foundation
import Security

/// API keys for remote models, one per provider ID, as generic passwords in the login Keychain. Keys never go to
/// UserDefaults, `jot settings`, diagnostics or logs.
public enum ModelKeyStore {
    static let service = "space.jot.app.model-key"

    // MARK: Provider-scoped API

    public static func key(forProviderID id: String) -> String? {
        var query = baseQuery(account: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Reads the key for `entry`, migrating transparently from `entry.legacyKeyAccount` on first access if needed.
    public static func key(for entry: ProviderEntry) -> String? {
        if let existing = key(forProviderID: entry.id) { return existing }
        guard let legacy = entry.legacyKeyAccount, legacy != entry.id, let migrated = key(forProviderID: legacy) else { return nil }
        _ = save(migrated, forProviderID: entry.id)
        return migrated
    }

    public static func hasKey(forProviderID id: String) -> Bool { key(forProviderID: id) != nil }

    public static func hasKey(for entry: ProviderEntry) -> Bool {
        if hasKey(forProviderID: entry.id) { return true }
        guard let legacy = entry.legacyKeyAccount, legacy != entry.id else { return false }
        return hasKey(forProviderID: legacy)
    }

    /// Saves the key, replacing any earlier one. A blank key removes it.
    @discardableResult
    public static func save(_ key: String, forProviderID id: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return remove(forProviderID: id) }
        let data = Data(key.utf8)
        let status = SecItemUpdate(baseQuery(account: id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = baseQuery(account: id)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Jot model API key"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func remove(forProviderID id: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: id) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: Legacy format-scoped compatibility

    public static func key(for format: RemoteModelConfiguration.Format) -> String? {
        key(forProviderID: format.rawValue)
    }

    public static func hasKey(for format: RemoteModelConfiguration.Format) -> Bool {
        hasKey(forProviderID: format.rawValue)
    }

    @discardableResult
    public static func save(_ key: String, for format: RemoteModelConfiguration.Format) -> Bool {
        save(key, forProviderID: format.rawValue)
    }

    @discardableResult
    public static func remove(for format: RemoteModelConfiguration.Format) -> Bool {
        remove(forProviderID: format.rawValue)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}

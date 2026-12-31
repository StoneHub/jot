import Foundation
import Security

/// API keys for remote models, one per provider ID, as generic passwords in the login Keychain. Keys never go to
/// UserDefaults, `jot settings`, diagnostics or logs.
public enum ModelKeyStore {
    static let service = "space.jot.app.model-key"
    private static func addAttributes() -> [String: Any] {
        [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: "Jot model API key",
        ]
    }

    // MARK: Provider-scoped API

    public static func key(forProviderID id: String) -> String? {
        let result = KeychainItem.read(query: baseQuery(account: id))
        guard result.status == errSecSuccess, let data = result.data else { return nil }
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
        return KeychainItem.upsert(Data(key.utf8), query: baseQuery(account: id), addAttributes: addAttributes()).status == errSecSuccess
    }

    @discardableResult
    public static func remove(forProviderID id: String) -> Bool {
        let status = KeychainItem.delete(query: baseQuery(account: id))
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}

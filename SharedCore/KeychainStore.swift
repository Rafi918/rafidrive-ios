import Foundation
import Security

/// Server URL + app token, stored only in Keychain (never in code, never in
/// UserDefaults). The keychain-access-groups entitlement lists one shared
/// group first in every target, so the default access group is the shared
/// one and the Share Extension can read the same credentials.
enum KeychainStore {
    private enum Key: String {
        case serverURL = "serverURL"
        case appToken = "appToken"
        case folder = "folder"
    }

    static var serverURL: String? {
        get { read(.serverURL) }
        set { write(.serverURL, newValue) }
    }

    static var appToken: String? {
        get { read(.appToken) }
        set { write(.appToken, newValue) }
    }

    /// Default destination folder on the server (may be empty).
    static var folder: String {
        get { read(.folder) ?? "" }
        set { write(.folder, newValue) }
    }

    static var isConfigured: Bool {
        guard let url = serverURL, !url.isEmpty,
              let token = appToken, !token.isEmpty else { return false }
        return true
    }

    /// Stable identity for cache / registry namespacing. Changes when
    /// the configured origin or token changes.
    static var serverIdentity: String {
        let origin = EndpointValidator.originIdentity(serverURL ?? "") ?? "unconfigured"
        let token = appToken ?? ""
        let suffix = token.isEmpty ? "none" : String(token.suffix(8))
        return origin + "|" + suffix
    }

    /// Write URL + token together. A blank token is accepted only when
    /// the origin is unchanged; a new origin requires an explicit token.
    @discardableResult
    static func saveCredentials(url: String, token: String?) -> Bool {
        let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = serverURL ?? ""
        let originChanged = !previous.isEmpty
            && !EndpointValidator.originsMatch(previous, normalized)
        if originChanged {
            guard let token, !token.isEmpty else { return false }
        }
        serverURL = normalized
        if let token, !token.isEmpty { appToken = token }
        guard let storedURL = serverURL, storedURL == normalized else { return false }
        if let token, !token.isEmpty {
            return appToken == token
        }
        return !(appToken ?? "").isEmpty
    }

    static func clearAll() {
        for key in [Key.serverURL, .appToken, .folder] { write(key, nil) }
    }

    // MARK: - Primitives

    private static func baseQuery(_ key: Key) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedConstants.keychainService,
            kSecAttrAccount as String: key.rawValue,
        ]
    }

    private static func read(_ key: Key) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ key: Key, _ value: String?) {
        let query = baseQuery(key)
        guard let value, !value.isEmpty,
              let data = value.data(using: .utf8) else {
            SecItemDelete(query as CFDictionary)
            return
        }
        // Update first, add only if missing: delete-then-add loses the
        // stored credential entirely if the add fails.
        let update: [String: Any] = [
            kSecValueData as String: data,
            // AfterFirstUnlock: background uploads must read the token
            // while the phone is locked (after first unlock since
            // reboot). ThisDeviceOnly: never leaves via backup.
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary,
                                   update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            for (k, v) in update { attributes[k] = v }
            SecItemAdd(attributes as CFDictionary, nil)
        }
    }
}

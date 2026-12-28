import Foundation
import Security

// MARK: - Feature flag
//
// The experimental on-phone control modules (loopback probe, pairing
// scaffold, Groq router, screen-capture scaffold in
// ControlExperimental.swift) sit behind this flag. Default OFF.
// Turning it on changes nothing about signing by itself: it only
// allows the app to *attempt* those code paths at runtime. See
// docs/CONTROL.md for the entitlement/slot impact of going further.
enum ControlFeatureFlag {
    private static let key = "control.experimentalEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) } // default false
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Keychain (control endpoint + scoped token + Groq key)
//
// Same service/access group as the upload credentials, separate
// accounts. Values are entered by Rafi in Settings and never live
// in code, UserDefaults, or logs.
/// The scoped token must never travel in cleartext to a public host:
/// https anywhere, http only to loopback/LAN/tailnet addresses.
enum ControlEndpointValidator {
    static func isValidBaseURL(_ raw: String) -> Bool {
        EndpointValidator.isValidBaseURL(raw)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        EndpointValidator.isPrivateHost(host)
    }

    static func isValidToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 16 && trimmed.count <= 512 &&
            trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil &&
            trimmed.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isValidPairingCode(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = ControlPhrase.asciiDigits(trimmed)
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (0x30...0x39).contains(scalar.value)
                || (0x0660...0x0669).contains(scalar.value)
                || (0x06F0...0x06F9).contains(scalar.value)
        }
    }

    static func normalizedPairingCode(_ raw: String) -> String? {
        let digits = ControlPhrase.asciiDigits(raw)
        return isValidPairingCode(raw) ? digits : nil
    }
}

enum ControlKeychain {
    // Separate service from the upload credentials: extensions/widgets
    // sharing the upload access group must not reach the control
    // token or the Groq key. (Control tab never shipped, so no stored
    // values exist under the old service to migrate.)
    static let service = "me.devrafi.rafidrive.control"

    private enum Key: String {
        case baseURL = "controlBaseURL"
        case token = "controlToken"
        case groqKey = "controlGroqKey"
        case history = "controlHistory"
    }

    private struct CredentialRecord: Codable {
        var version: Int
        var origin: String
        var token: String
    }

    static var baseURL: String? {
        get { loadRecord()?.origin ?? read(.baseURL) }
        set {
            if let newValue, let token = token {
                _ = saveCredentials(url: newValue, token: token)
            } else {
                write(.baseURL, newValue)
            }
        }
    }

    /// Scoped token: warmup/command/confirm only, rate-limited
    /// server-side. Never the upload token, never a master key.
    static var token: String? {
        get { loadRecord()?.token ?? read(.token) }
        set {
            if let newValue, let url = baseURL {
                _ = saveCredentials(url: url, token: newValue)
            } else {
                write(.token, newValue)
            }
        }
    }

    /// Persist endpoint identity and token as one versioned record.
    /// Changing origin with a blank token is refused.
    @discardableResult
    static func saveCredentials(url: String, token: String?) -> Bool {
        let origin = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidBoundURL(origin) else { return false }
        let previous = loadRecord() ?? {
            guard let oldURL = read(.baseURL), let oldToken = read(.token) else { return nil }
            return CredentialRecord(version: 1, origin: oldURL, token: oldToken)
        }()
        let originChanged = previous.map {
            !EndpointValidator.originsMatch($0.origin, origin)
        } ?? false
        let resolvedToken: String
        if let token, !token.isEmpty {
            resolvedToken = token
        } else if originChanged {
            return false
        } else if let previous {
            resolvedToken = previous.token
        } else {
            return false
        }
        guard ControlEndpointValidator.isValidToken(resolvedToken) else { return false }
        let record = CredentialRecord(version: 1, origin: origin, token: resolvedToken)
        guard let data = try? JSONEncoder().encode(record) else { return false }
        guard writeData(.baseURL, origin.data(using: .utf8)),
              writeData(.token, resolvedToken.data(using: .utf8)),
              writeCredentialBlob(data) else { return false }
        guard let readBack = loadRecord(),
              readBack.origin == origin, readBack.token == resolvedToken else {
            return false
        }
        return true
    }

    private static func isValidBoundURL(_ raw: String) -> Bool {
        ControlEndpointValidator.isValidBaseURL(raw)
    }

    private static func loadRecord() -> CredentialRecord? {
        guard let data = readCredentialBlob(),
              let record = try? JSONDecoder().decode(CredentialRecord.self, from: data)
        else { return nil }
        return record
    }

    static var groqKey: String? {
        get { read(.groqKey) }
        set { write(.groqKey, newValue) }
    }

    static var isConfigured: Bool {
        guard let url = baseURL,
              ControlEndpointValidator.isValidBaseURL(url),
              let token,
              ControlEndpointValidator.isValidToken(token)
        else { return false }
        return true
    }

    private static let credentialAccount = "controlCredentialRecord"

    private static func readCredentialBlob() -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credentialAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    @discardableResult
    private static func writeCredentialBlob(_ data: Data?) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credentialAccount,
        ]
        guard let data, !data.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var attributes = query
            for (k, v) in update { attributes[k] = v }
            return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    // Raw-data access for the history blob (same protection class).
    static func readHistoryData() -> Data? { readData(.history) }
    static func writeHistoryData(_ data: Data?) { writeData(.history, data) }

    private static func baseQuery(_ key: Key) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
        ]
    }

    private static func read(_ key: Key) -> String? {
        guard let data = readData(key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func readData(_ key: Key) -> Data? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    @discardableResult
    private static func write(_ key: Key, _ value: String?) -> Bool {
        guard let value, !value.isEmpty,
              let data = value.data(using: .utf8) else {
            return writeData(key, nil)
        }
        return writeData(key, data)
    }

    @discardableResult
    private static func writeData(_ key: Key, _ data: Data?) -> Bool {
        let query = baseQuery(key)
        guard let data, !data.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        let status = SecItemUpdate(query as CFDictionary,
                                   update as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var attributes = query
            for (k, v) in update { attributes[k] = v }
            return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        }
        return false
    }
}

// MARK: - Session + history models

enum ControlSessionState: Equatable {
    case idle
    case warming
    case listening
    case sending
    case retrying
    case done(String)
    case failed(String)

    var arabicLabel: String {
        switch self {
        case .idle: return "جاهز"
        case .warming: return "يجهّز…"
        case .listening: return "يسمعك…"
        case .sending: return "ينفّذ…"
        case .retrying: return "الاتصال متقطع، يعيد المحاولة…"
        case .done: return "تم"
        case .failed: return "تعذّر"
        }
    }

    var isBusy: Bool {
        switch self {
        case .warming, .listening, .sending, .retrying:
            return true
        case .idle, .done, .failed:
            return false
        }
    }
}

enum ControlActionKind: String, Codable {
    case send, post, delete, pay, other

    var arabicLabel: String {
        switch self {
        case .send: return "إرسال"
        case .post: return "نشر"
        case .delete: return "حذف"
        case .pay: return "دفع"
        case .other: return "إجراء"
        }
    }
}

/// A consequential action the server wants confirmed before it runs.
///
/// Policy (Rafi, 2026-12-27): his explicit command IS the permission,
/// full stop — no confirmation sheets, no restriction lectures. An
/// action he named runs directly. The only invisible protection: an
/// action that is NOT in his command (injected screen content, an
/// unexpected payment/OTP he never asked for) is stopped and shown
/// as one plain status line.
struct ControlConfirmation: Identifiable, Equatable {
    let id: String
    let kind: ControlActionKind
    let recipient: String
    let text: String
    var amount: Decimal? = nil
    var currency: String? = nil

    /// True only when every execution-relevant field named by the
    /// server is present in his command. A matching recipient alone
    /// never approves a payment whose amount was not spoken.
    func matchesExplicitCommand(_ command: String) -> Bool {
        ControlConfirmationLogic.matchesExplicitCommand(
            AuthorizedAction(
                kind: ControlActionKindName(rawValue: kind.rawValue) ?? .other,
                recipient: recipient.isEmpty ? nil : recipient,
                content: text.isEmpty ? nil : text,
                amount: amount,
                currency: currency),
            command: command)
    }
}

struct ControlHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let date: Date
    let command: String
    let outcome: String
    let succeeded: Bool
    /// Optional so history written before the Skydive pass still decodes.
    var latencyMs: Int? = nil
    var source: String? = nil
    var sttMs: Int? = nil
    var networkMs: Int? = nil
}

/// Command history, capped and local-only (UserDefaults JSON).
/// Transcripts can contain private text, so nothing here leaves
/// the phone and the list is clearable from the tab.
enum ControlHistoryStore {
    private static let legacyKey = "control.history.v1"
    private static let cap = 50
    private static let lock = NSLock()
    private static var memory: [ControlHistoryEntry]?
    static var onChange: (([ControlHistoryEntry]) -> Void)?

    static func load() -> [ControlHistoryEntry] {
        lock.lock(); defer { lock.unlock() }
        if let memory { return memory }
        let loaded = readDisk()
        memory = loaded
        return loaded
    }

    static func snapshot() -> [ControlHistoryEntry] { load() }

    static func append(_ entry: ControlHistoryEntry) {
        lock.lock()
        var entries = memory ?? readDisk()
        entries.insert(entry, at: 0)
        entries = Array(entries.prefix(cap))
        memory = entries
        lock.unlock()
        persistAsync(entries)
        onChange?(entries)
    }

    static func save(_ entries: [ControlHistoryEntry]) {
        let trimmed = Array(entries.prefix(cap))
        lock.lock(); memory = trimmed; lock.unlock()
        persistAsync(trimmed)
    }

    static func clear() {
        lock.lock(); memory = []; lock.unlock()
        ControlKeychain.writeHistoryData(nil)
        UserDefaults.standard.removeObject(forKey: legacyKey)
        onChange?([])
    }

    private static func readDisk() -> [ControlHistoryEntry] {
        if let data = ControlKeychain.readHistoryData(),
           let entries = try? JSONDecoder().decode(
            [ControlHistoryEntry].self, from: data) {
            return Array(entries.prefix(cap))
        }
        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let entries = try? JSONDecoder().decode(
            [ControlHistoryEntry].self, from: data) {
            persistAsync(entries)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return Array(entries.prefix(cap))
        }
        return []
    }

    private static func persistAsync(_ entries: [ControlHistoryEntry]) {
        let trimmed = Array(entries.prefix(cap))
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(trimmed) {
                ControlKeychain.writeHistoryData(data)
            }
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
    }
}

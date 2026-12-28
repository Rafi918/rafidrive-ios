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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return isPrivateHost(host)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        // IPv6 only when the host actually looks like an address.
        // `hasPrefix("fc")` used to treat hostnames such as
        // fcbarcelona.com as unique-local and allow cleartext HTTP.
        if host.contains(":") {
            if host == "::1" || host.hasPrefix("fe80:") ||
                host.hasPrefix("fc") || host.hasPrefix("fd") {
                return true
            }
            return false
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) })
        else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true  // tailnet CGNAT
        default: return false
        }
    }

    static func isValidToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 16 && trimmed.count <= 512 &&
            trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil &&
            trimmed.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isValidPairingCode(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count == 6 && trimmed.allSatisfy(\.isNumber)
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

    static var baseURL: String? {
        get { read(.baseURL) }
        set { write(.baseURL, newValue) }
    }

    /// Scoped token: warmup/command/confirm only, rate-limited
    /// server-side. Never the upload token, never a master key.
    static var token: String? {
        get { read(.token) }
        set { write(.token, newValue) }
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

    /// True only when this is exactly what his command named: the
    /// action verb itself must be in his words (a negated command
    /// never matches), and recipient+text must be non-empty and
    /// present verbatim. An empty-field confirmation from a buggy or
    /// hostile server therefore never auto-approves — including pay.
    func matchesExplicitCommand(_ command: String) -> Bool {
        let haystack = " " + command.lowercased() + " "
        let negations = [" لا ", " ما ", " مو ", "never", "don't", "do not"]
        if negations.contains(where: { haystack.contains($0) }) {
            return false
        }
        let verbs: [String]
        switch kind {
        case .send: verbs = ["ارسل", "أرسل", "دز", "ابعث", "send"]
        case .post: verbs = ["انشر", "نشر", "post"]
        case .delete: verbs = ["احذف", "امسح", "delete"]
        case .pay: verbs = ["ادفع", "دفع", "pay", "اشتري", "شراء", "buy"]
        case .other: return false
        }
        guard verbs.contains(where: { haystack.contains($0) }) else {
            return false
        }
        let recipientOK = !recipient.isEmpty &&
            haystack.contains(recipient.lowercased())
        let textOK = !text.isEmpty &&
            haystack.contains(text.lowercased())
        // Send/post need both fields named; delete/pay need the
        // target/text named. Empty never rides on his permission.
        switch kind {
        case .send, .post: return recipientOK && textOK
        case .delete, .pay: return recipientOK || textOK
        case .other: return false
        }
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

    static func load() -> [ControlHistoryEntry] {
        if let data = ControlKeychain.readHistoryData(),
           let entries = try? JSONDecoder().decode(
            [ControlHistoryEntry].self, from: data) {
            return Array(entries.prefix(cap))
        }
        // One-time migration: transcripts are private text and do not
        // belong in UserDefaults (backed up, unprotected).
        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let entries = try? JSONDecoder().decode(
            [ControlHistoryEntry].self, from: data) {
            save(entries)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return Array(entries.prefix(cap))
        }
        return []
    }

    static func save(_ entries: [ControlHistoryEntry]) {
        let trimmed = Array(entries.prefix(cap))
        if let data = try? JSONEncoder().encode(trimmed) {
            ControlKeychain.writeHistoryData(data)
        }
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }

    static func clear() {
        ControlKeychain.writeHistoryData(nil)
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }
}

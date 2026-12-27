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
enum ControlKeychain {
    private enum Key: String {
        case baseURL = "controlBaseURL"
        case token = "controlToken"
        case groqKey = "controlGroqKey"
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
        guard let url = baseURL, !url.isEmpty,
              let token, !token.isEmpty else { return false }
        return true
    }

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
        let update: [String: Any] = [
            kSecValueData as String: data,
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

// MARK: - Session + history models

enum ControlSessionState: Equatable {
    case idle
    case warming
    case listening
    case sending
    case done(String)
    case failed(String)

    var arabicLabel: String {
        switch self {
        case .idle: return "جاهز"
        case .warming: return "يجهّز…"
        case .listening: return "يسمعك…"
        case .sending: return "ينفّذ…"
        case .done: return "تم"
        case .failed: return "تعذّر"
        }
    }

    var isBusy: Bool {
        switch self {
        case .warming, .listening, .sending:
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

    /// True when this is exactly what his command named. Matching is
    /// strict (recipient + full text must appear in his words) so
    /// injected screen text cannot ride on his permission; a payment
    /// he himself named matches and runs like anything else.
    func matchesExplicitCommand(_ command: String) -> Bool {
        let haystack = command.lowercased()
        let recipientOK = recipient.isEmpty
            || haystack.contains(recipient.lowercased())
        let textOK = text.isEmpty
            || haystack.contains(text.lowercased())
        return recipientOK && textOK
    }
}

struct ControlHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let date: Date
    let command: String
    let outcome: String
    let succeeded: Bool
}

/// Command history, capped and local-only (UserDefaults JSON).
/// Transcripts can contain private text, so nothing here leaves
/// the phone and the list is clearable from the tab.
enum ControlHistoryStore {
    private static let key = "control.history.v1"
    private static let cap = 50

    static func load() -> [ControlHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode(
                [ControlHistoryEntry].self, from: data) else { return [] }
        return entries
    }

    static func save(_ entries: [ControlHistoryEntry]) {
        let trimmed = Array(entries.prefix(cap))
        if let data = try? JSONEncoder().encode(trimmed) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

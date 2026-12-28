import Foundation

/// User-editable phrase → action mappings. Stored locally; never
/// leaves the phone. A macro can open a Shortcut, a URL scheme, or
/// rewrite the utterance into a Kali server command.
struct ControlMacro: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case shortcut
        case url
        case server
    }

    var id: UUID
    var phrase: String
    var kind: Kind
    var payload: String

    init(id: UUID = UUID(), phrase: String, kind: Kind, payload: String) {
        self.id = id
        self.phrase = phrase
        self.kind = kind
        self.payload = payload
    }
}

enum ControlMacroStore {
    private static let key = "control.macros.v1"
    private static let cap = 40

    static func load() -> [ControlMacro] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([ControlMacro].self, from: data)
        else { return [] }
        return Array(items.prefix(cap))
    }

    static func save(_ items: [ControlMacro]) {
        let trimmed = Array(items.prefix(cap))
        if let data = try? JSONEncoder().encode(trimmed) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func match(_ utterance: String) -> ControlMacro? {
        let needle = ControlPhrase.stripFillers(ControlPhrase.normalize(utterance))
        guard !needle.isEmpty else { return nil }
        let items = load()
        if let exact = items.first(where: { ControlPhrase.normalize($0.phrase) == needle }) {
            return exact
        }
        // Fuzzy: short ASR slips still hit a saved macro, but only
        // when the phrase is long enough that a 1–2 edit match is safe.
        return items.first { macro in
            let phrase = ControlPhrase.normalize(macro.phrase)
            guard phrase.count >= 4, needle.count >= 4 else { return false }
            let distance = ControlPhrase.levenshtein(phrase, needle)
            return distance <= (phrase.count >= 10 ? 2 : 1)
        }
    }
}

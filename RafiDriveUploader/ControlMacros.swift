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
        cached = trimmed
    }

    private static var cached: [ControlMacro]?

    static func match(_ utterance: String) -> ControlMacro? {
        let items = cached ?? load()
        cached = items
        let candidates = items.map { macro in
            MacroMatcher.Candidate(
                phrase: macro.phrase,
                risky: macro.kind == .server && ControlRouting.isRisky(macro.payload),
                parameterized: macro.payload.contains("{") || macro.phrase.contains("{"))
        }
        guard let winner = MacroMatcher.match(utterance: utterance, candidates: candidates)
        else { return nil }
        return items.first { $0.phrase == winner.phrase }
    }
}

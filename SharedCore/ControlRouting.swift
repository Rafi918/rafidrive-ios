import Foundation

/// Pure routing helpers shared by the app and the Swift regression suite.
enum ControlRouting {
    static let actionVerbs: Set<String> = [
        "افتح", "اتصل", "رساله", "ابحث", "شغل", "انسخ", "احذف",
        "ادفع", "انشر", "اختصار",
    ]

    static let sequenceMarkers: [String] = [
        "ومن بعدها", "بعد ما تخلص", "وبعدين", "وبعدها", "بعدين",
        "عقبها", "وراها", "ثم", "and then", "then",
    ]

    static func isCompound(_ raw: String) -> Bool {
        let parsed = ParsedUtterance.parse(raw)
        let text = " " + parsed.normalized + " "
        if sequenceMarkers.contains(where: { text.contains(" \($0) ") || text.contains($0) }) {
            return true
        }
        let tokens = parsed.normalized.split(separator: " ").map(String.init)
        var verbs = 0
        for (index, token) in tokens.enumerated() {
            let bare = token.hasPrefix("و") && token.count > 2
                ? String(token.dropFirst()) : token
            if actionVerbs.contains(bare) {
                verbs += 1
                if verbs >= 2 { return true }
            }
            if token == "و", index + 1 < tokens.count,
               actionVerbs.contains(tokens[index + 1]) {
                verbs += 1
                if verbs >= 2 { return true }
            }
        }
        return false
    }

    static func isRisky(_ raw: String) -> Bool {
        let tokens = Set(ControlPhrase.normalize(raw).split(separator: " ").map(String.init))
        let risky: Set<String> = ["احذف", "ادفع", "دفع", "pay", "حول", "تحويل", "delete"]
        return !tokens.isDisjoint(with: risky)
    }

    static func isConfirm(_ raw: String) -> Bool {
        let text = ControlPhrase.stripFillers(ControlPhrase.normalize(raw))
        return ["اكد", "اكيد", "نعم", "اي", "اي نعم", "موافق", "yes", "confirm", "أكيد"]
            .map { ControlPhrase.normalize($0) }
            .contains(text)
            || ["اكد", "اكيد", "نعم", "اي", "اي نعم", "موافق", "yes", "confirm"].contains(text)
    }

    static func isDeny(_ raw: String) -> Bool {
        let text = ControlPhrase.stripFillers(ControlPhrase.normalize(raw))
        let deny: Set<String> = [
            "لا", "الغاء", "الغي", "كنسل", "cancel", "no",
            "لا شكرا", "لا شكراً", "لا اكد", "مو هسه", "لا مو",
        ]
        return deny.contains(text) || deny.contains(ControlPhrase.normalize(raw))
    }

    static func isCancel(_ raw: String) -> Bool {
        let parsed = ParsedUtterance.parse(raw)
        var text = parsed.normalized
        if text.hasPrefix("رافي ") { text = String(text.dropFirst(5)) }
        if text.hasPrefix("يا رافي ") { text = String(text.dropFirst(8)) }
        let cleaned = ControlPhrase.stripFillers(text)
        return ["الغي", "الغاء", "كنسل", "وقف الامر",
                "ايقاف الامر", "cancel", "abort"].contains(cleaned)
    }

    static func isStopCommand(_ raw: String) -> Bool {
        let cleaned = ControlPhrase.normalize(raw)
        let stop: Set<String> = [
            "كافي", "خلص", "خلاص", "انتهي", "انتهى", "بس كافي", "بس خلص",
            "كافي خلص", "وقف الاستماع", "ايقاف الاستماع", "وقف",
        ]
        return stop.contains(cleaned)
    }

    /// Wake word alone returns empty remainder. Wake + command returns
    /// the original payload slice so `A/B-42` is preserved.
    static func stripWakeWord(_ raw: String, wakeWord: String) -> String? {
        let parsed = ParsedUtterance.parse(raw)
        let wake = ControlPhrase.normalize(wakeWord)
        guard !wake.isEmpty else { return raw }
        let tokens = parsed.tokens
        if tokens.map(\.normalized) == [wake]
            || tokens.map(\.normalized) == ["يا", wake] {
            return ""
        }
        if tokens.count >= 2, tokens[0].normalized == wake {
            return String(parsed.raw[tokens[1].range.lowerBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if tokens.count >= 3, tokens[0].normalized == "يا",
           tokens[1].normalized == wake {
            return String(parsed.raw[tokens[2].range.lowerBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    static func hasNegation(_ raw: String) -> Bool {
        let haystack = " " + ControlPhrase.normalize(raw) + " "
        let negations = [
            " لا ", " ما ", " مو ", " مب ", " لاا ", " بدون ",
            " never ", " don't ", " do not ", " لاتدفع ", " لاتحذف ",
        ]
        if negations.contains(where: { haystack.contains($0) }) { return true }
        let tokens = ControlPhrase.normalize(raw).split(separator: " ").map(String.init)
        return tokens.contains(where: {
            $0 == "لا" || $0 == "مو" || $0 == "ما" || $0.hasPrefix("لا") && $0.count > 2
                && actionVerbs.contains(String($0.dropFirst(2)))
        })
    }
}

enum ControlActionKindName: String, Codable {
    case send, post, delete, pay, other
}

struct AuthorizedAction: Equatable {
    var kind: ControlActionKindName
    var recipient: String?
    var content: String?
    var amount: Decimal?
    var currency: String?
}

enum ControlConfirmationLogic {
    static func matchesExplicitCommand(_ action: AuthorizedAction, command: String) -> Bool {
        if ControlRouting.hasNegation(command) { return false }
        let parsed = ParsedUtterance.parse(command)
        let tokens = Set(parsed.normalized.split(separator: " ").map(String.init))
        let verbs: Set<String>
        switch action.kind {
        case .send: verbs = ["ارسل", "دز", "ابعث", "رساله", "send"]
        case .post: verbs = ["انشر", "نشر", "post"]
        case .delete: verbs = ["احذف", "امسح", "delete"]
        case .pay: verbs = ["ادفع", "دفع", "pay", "اشتري", "شراء", "buy"]
        case .other: return false
        }
        guard !tokens.isDisjoint(with: verbs) else { return false }

        switch action.kind {
        case .send, .post:
            guard fieldPresent(action.recipient, in: parsed),
                  fieldPresent(action.content, in: parsed) else { return false }
            return extraRecipientsAbsent(action.recipient, in: parsed)
        case .delete:
            guard fieldPresent(action.recipient, in: parsed)
                    || fieldPresent(action.content, in: parsed) else { return false }
            if let recipient = action.recipient, !recipient.isEmpty,
               let content = action.content, !content.isEmpty {
                return fieldPresent(recipient, in: parsed)
                    && fieldPresent(content, in: parsed)
            }
            return true
        case .pay:
            guard let amount = action.amount else { return false }
            guard amountMatches(amount, in: parsed) else { return false }
            if let currency = action.currency, !currency.isEmpty {
                guard currencyMatches(currency, in: parsed) else { return false }
            }
            if let recipient = action.recipient, !recipient.isEmpty {
                guard fieldPresent(recipient, in: parsed) else { return false }
            }
            if let content = action.content, !content.isEmpty {
                guard fieldPresent(content, in: parsed) else { return false }
            }
            return extraRecipientsAbsent(action.recipient, in: parsed)
        case .other:
            return false
        }
    }

    private static func fieldPresent(_ field: String?, in parsed: ParsedUtterance) -> Bool {
        guard let field, !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        let needle = ControlPhrase.normalize(field)
        if needle.isEmpty { return false }
        if parsed.normalized.contains(needle) { return true }
        return parsed.raw.lowercased().contains(field.lowercased())
    }

    private static func extraRecipientsAbsent(_ recipient: String?,
                                              in parsed: ParsedUtterance) -> Bool {
        let phones = parsed.normalized.split(separator: " ").filter {
            $0.filter(\.isNumber).count >= 7
        }
        if phones.count > 1 { return false }
        _ = recipient
        return true
    }

    private static func amountMatches(_ amount: Decimal, in parsed: ParsedUtterance) -> Bool {
        let digits = ControlPhrase.asciiDigits(parsed.raw)
        let compact = NSDecimalNumber(decimal: amount).stringValue
            .replacingOccurrences(of: ",", with: "")
        if digits.contains(compact.filter(\.isNumber)) { return true }
        let normalized = parsed.normalized
        if normalized.contains(compact) { return true }
        if compact.hasSuffix("000"), compact.count > 3 {
            let thousands = String(compact.dropLast(3))
            if normalized.contains(thousands + " الاف")
                || normalized.contains(thousands + " الف")
                || parsed.raw.contains(thousands + " آلاف")
                || parsed.raw.contains(thousands + " ألف") {
                return true
            }
        }
        return false
    }

    private static func currencyMatches(_ currency: String, in parsed: ParsedUtterance) -> Bool {
        let needle = ControlPhrase.normalize(currency)
        if parsed.normalized.contains(needle) { return true }
        let aliases: [String: [String]] = [
            "iqd": ["دينار", "دنانير", "الف", "الاف"],
            "usd": ["دولار", "دولارات"],
        ]
        let key = currency.lowercased()
        return (aliases[key] ?? []).contains { parsed.normalized.contains($0) }
    }
}

enum MacroMatcher {
    struct Candidate: Equatable {
        var phrase: String
        var risky: Bool
        var parameterized: Bool
    }

    /// Exact match first, then a unique fuzzy winner. Ties and risky /
    /// parameterized macros never fuzzy-match.
    static func match(utterance: String, candidates: [Candidate]) -> Candidate? {
        let needle = ControlPhrase.stripFillers(ControlPhrase.normalize(utterance))
        guard !needle.isEmpty, needle.count <= 80 else { return nil }
        if let exact = candidates.first(where: {
            ControlPhrase.normalize($0.phrase) == needle
                || ControlPhrase.stripFillers(ControlPhrase.normalize($0.phrase)) == needle
        }) {
            return exact
        }
        var scored: [(Candidate, Int)] = []
        for candidate in candidates {
            if candidate.risky || candidate.parameterized { continue }
            let phrase = ControlPhrase.stripFillers(ControlPhrase.normalize(candidate.phrase))
            guard phrase.count >= 4, needle.count >= 4, phrase.count <= 80 else { continue }
            let budget = phrase.count >= 10 ? 2 : 1
            let distance = ControlPhrase.levenshtein(phrase, needle, limit: budget)
            if distance <= budget {
                scored.append((candidate, distance))
            }
        }
        guard let best = scored.map(\.1).min() else { return nil }
        let winners = scored.filter { $0.1 == best }
        return winners.count == 1 ? winners[0].0 : nil
    }
}

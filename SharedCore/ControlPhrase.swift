import Foundation

/// One classified token that still points at the original utterance.
struct PhraseToken: Equatable {
    let raw: String
    let normalized: String
    let range: Range<String.Index>
}

/// Raw + normalized views of one utterance. Classification uses
/// `normalized`; payloads (URLs, clipboard, shortcut names, bodies)
/// are sliced from `raw` so Latin case, symbols, and message text
/// survive.
struct ParsedUtterance: Equatable {
    let raw: String
    let normalized: String
    let tokens: [PhraseToken]

    static func parse(_ raw: String) -> ParsedUtterance {
        ControlPhrase.parse(raw)
    }

    func rawSlice(fromToken index: Int) -> String {
        guard tokens.indices.contains(index) else { return "" }
        return String(raw[tokens[index].range.lowerBound...]).trimmingCharacters(
            in: .whitespacesAndNewlines)
    }

    func rawPayload(afterNormalizedPrefix prefix: String) -> String? {
        let needle = ControlPhrase.stripFillers(prefix)
        let classified = ControlPhrase.stripFillers(normalized)
        guard classified == needle || classified.hasPrefix(needle + " ") else { return nil }
        let prefixCount = needle.split(separator: " ").count
        let kept = tokens.filter { !ControlPhrase.fillers.contains($0.normalized) }
        guard kept.count > prefixCount else { return "" }
        return String(raw[kept[prefixCount].range.lowerBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Shared Arabic / Iraqi / mixed-English cleanup for stop words,
/// wake words, macros, and the Tier-0 router.
enum ControlPhrase {
    static let fillers: Set<String> = [
        "بالله", "هسه", "هسع", "عفيه", "عفية", "يعني", "بس",
        "ممكن", "اريدك", "اريدج", "خلي", "خليني", "يا",
        "please", "pls",
    ]

    static func parse(_ raw: String) -> ParsedUtterance {
        var tokens: [PhraseToken] = []
        var index = raw.startIndex
        while index < raw.endIndex {
            while index < raw.endIndex, isSeparator(raw[index]) {
                index = raw.index(after: index)
            }
            guard index < raw.endIndex else { break }
            let start = index
            while index < raw.endIndex, !isSeparator(raw[index]) {
                index = raw.index(after: index)
            }
            let slice = String(raw[start..<index])
            let normalized = normalizeToken(slice)
            if !normalized.isEmpty {
                tokens.append(PhraseToken(raw: slice, normalized: normalized,
                                          range: start..<index))
            }
        }
        return ParsedUtterance(
            raw: raw,
            normalized: tokens.map(\.normalized).joined(separator: " "),
            tokens: tokens)
    }

    static func normalize(_ raw: String) -> String {
        parse(raw).normalized
    }

    /// Drop spoken fillers so «بالله افتحلي يوتيوب هسه» still matches.
    static func stripFillers(_ normalized: String) -> String {
        let kept = normalized.split(separator: " ").map(String.init)
            .filter { !fillers.contains($0) }
        return kept.joined(separator: " ")
    }

    static func asciiDigits(_ raw: String) -> String {
        String(raw.unicodeScalars.compactMap { scalar -> Character? in
            if (0x30...0x39).contains(scalar.value) {
                return Character(scalar)
            }
            if (0x0660...0x0669).contains(scalar.value) {
                return Character(UnicodeScalar(0x30 + (scalar.value - 0x0660))!)
            }
            if (0x06F0...0x06F9).contains(scalar.value) {
                return Character(UnicodeScalar(0x30 + (scalar.value - 0x06F0))!)
            }
            return nil
        })
    }

    static func levenshtein(_ a: String, _ b: String, limit: Int = .max) -> Int {
        let left = Array(a), right = Array(b)
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }
        if abs(left.count - right.count) > limit { return limit + 1 }
        var prev = Array(0...right.count)
        for i in 1...left.count {
            var current = [i] + Array(repeating: 0, count: right.count)
            var rowMin = current[0]
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(prev[j] + 1, current[j - 1] + 1, prev[j - 1] + cost)
                rowMin = min(rowMin, current[j])
            }
            if rowMin > limit { return limit + 1 }
            prev = current
        }
        return prev[right.count]
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy {
            !CharacterSet.alphanumerics.contains($0)
                && !(0x0600...0x06FF).contains($0.value)
        }
    }

    private static func normalizeToken(_ raw: String) -> String {
        var scalars: [UnicodeScalar] = []
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if (0x064B...0x0652).contains(value) || value == 0x0640 { continue }
            if let mapped = easternDigit(value) {
                scalars.append(UnicodeScalar(mapped)!)
                continue
            }
            scalars.append(foldArabic(scalar))
        }
        let folded = String(String.UnicodeScalarView(scalars))
            .replacingOccurrences(of: "گ", with: "ك")
            .replacingOccurrences(of: "چ", with: "ج")
            .replacingOccurrences(of: "ڤ", with: "ف")
            .replacingOccurrences(of: "پ", with: "ب")
            .lowercased()
        return canonicalizeToken(folded)
    }

    private static func easternDigit(_ value: UInt32) -> UInt32? {
        if (0x0660...0x0669).contains(value) { return 0x30 + (value - 0x0660) }
        if (0x06F0...0x06F9).contains(value) { return 0x30 + (value - 0x06F0) }
        return nil
    }

    private static func foldArabic(_ scalar: UnicodeScalar) -> UnicodeScalar {
        switch scalar.value {
        case 0x0622, 0x0623, 0x0625, 0x0671: return UnicodeScalar(0x0627)!
        case 0x0649: return UnicodeScalar(0x064A)!
        case 0x0629: return UnicodeScalar(0x0647)!
        case 0x0624: return UnicodeScalar(0x0648)!
        case 0x0626: return UnicodeScalar(0x064A)!
        default: return scalar
        }
    }

    private static func canonicalizeToken(_ token: String) -> String {
        if let mapped = appAliases[token] ?? verbAliases[token] ?? numberWords[token] {
            return mapped
        }
        if token.hasPrefix("و"), token.count > 2 {
            let rest = String(token.dropFirst())
            if let mapped = verbAliases[rest] ?? appAliases[rest] {
                return "و" + mapped
            }
        }
        if token.hasPrefix("ال"), token.count > 3 {
            let rest = String(token.dropFirst(2))
            if let mapped = appAliases[rest] ?? verbAliases[rest] {
                return mapped
            }
        }
        return token
    }

    static let appAliases: [String: String] = [
        "واتساب": "واتساب", "وتساب": "واتساب", "واتس": "واتساب",
        "whatsapp": "واتساب", "watsapp": "واتساب",
        "يوتيوب": "يوتيوب", "يوتوب": "يوتيوب", "youtube": "يوتيوب",
        "انستا": "انستغرام", "انستغرام": "انستغرام", "instagram": "انستغرام",
        "تليكرام": "تليكرام", "تلغرام": "تليكرام", "تلي": "تليكرام",
        "telegram": "تليكرام",
        "تيكتوك": "تيكتوك", "tiktok": "تيكتوك",
        "سفاري": "سفاري", "safari": "سفاري",
        "خرائط": "خرائط", "مابس": "خرائط", "maps": "خرائط",
        "اعدادات": "اعدادات", "settings": "اعدادات",
        "اختصارات": "اختصارات", "shortcuts": "اختصارات",
        "سناب": "سناب", "snapchat": "سناب",
        "بريد": "بريد", "ايميل": "بريد", "email": "بريد", "mail": "بريد",
    ]

    /// «شغل» stays distinct from «افتح» so media requests go to Kali.
    static let verbAliases: [String: String] = [
        "افتحلي": "افتح", "افتحى": "افتح", "فك": "افتح", "open": "افتح",
        "شغل": "شغل", "شغلي": "شغل",
        "خابر": "اتصل", "اتصلب": "اتصل", "دك": "اتصل", "دگ": "اتصل",
        "رن": "اتصل", "call": "اتصل",
        "دز": "رساله", "ابعث": "رساله", "راسل": "رساله", "رساله": "رساله",
        "sms": "رساله", "message": "رساله",
        "دور": "ابحث", "دورلي": "ابحث", "بحث": "ابحث", "ابحثعن": "ابحث",
        "بحثلي": "ابحث", "search": "ابحث",
        "انسخ": "انسخ", "copy": "انسخ",
        "احذف": "احذف", "امسح": "احذف", "delete": "احذف",
        "سكر": "اغلق", "اطفي": "اغلق", "طفي": "اغلق",
        "ارجع": "رجوع", "وري": "رجوع", "باك": "رجوع", "back": "رجوع",
        "كلي": "قل",
    ]

    private static let numberWords: [String: String] = [
        "صفر": "0", "واحد": "1", "اثنين": "2", "ثنين": "2", "ثلاثة": "3",
        "ثلاثه": "3", "اربعة": "4", "اربعه": "4", "خمسة": "5", "خمسه": "5",
        "ستة": "6", "سته": "6", "سبعة": "7", "سبعه": "7", "ثمانية": "8",
        "ثمانيه": "8", "تسعة": "9", "تسعه": "9",
    ]
}

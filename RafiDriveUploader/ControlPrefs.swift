import Foundation

/// Runtime knobs for the Skydive-style voice loop. All local, all
/// optional: defaults keep the previous continuous-mode behaviour
/// unless Rafi turns a knob in إعدادات التحكم.
enum ControlPrefs {
    private static let defaults = UserDefaults.standard

    static var localRouterEnabled: Bool {
        get { defaults.object(forKey: "control.localRouter") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "control.localRouter") }
    }

    static var ttsEnabled: Bool {
        get { defaults.object(forKey: "control.ttsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "control.ttsEnabled") }
    }

    static var wakeWordEnabled: Bool {
        get { defaults.bool(forKey: "control.wakeWordEnabled") }
        set { defaults.set(newValue, forKey: "control.wakeWordEnabled") }
    }

    static var wakeWord: String {
        get {
            let value = defaults.string(forKey: "control.wakeWord")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? "رافي" : value
        }
        set { defaults.set(newValue, forKey: "control.wakeWord") }
    }

    /// End-of-utterance silence. 0.9s is the fast default; 1.4s was
    /// the previous fixed window. Clamped so a bad setting cannot
    /// stall or chop speech.
    static var silenceTimeout: TimeInterval {
        get {
            let value = defaults.object(forKey: "control.silenceTimeout") as? Double ?? 0.9
            return min(max(value, 0.6), 2.0)
        }
        set { defaults.set(min(max(newValue, 0.6), 2.0), forKey: "control.silenceTimeout") }
    }

    static var voiceConfirmEnabled: Bool {
        get { defaults.object(forKey: "control.voiceConfirm") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "control.voiceConfirm") }
    }
}

/// Shared Arabic / Iraqi / mixed-English cleanup for stop words,
/// wake words, macros, and the Tier-0 router.
enum ControlPhrase {
    static func normalize(_ raw: String) -> String {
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
        let tokens = folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .map { canonicalizeToken($0.lowercased()) }
        return tokens.joined(separator: " ")
    }

    /// Drop spoken fillers so «بالله افتحلي يوتيوب هسه» still matches.
    static func stripFillers(_ normalized: String) -> String {
        let fillers: Set<String> = [
            "بالله", "هسه", "هسع", "عفيه", "عفية", "يعني", "بس",
            "ممكن", "اريدك", "اريدج", "خلي", "خليني", "يا",
            "please", "pls",
        ]
        let kept = normalized.split(separator: " ").map(String.init)
            .filter { !fillers.contains($0) }
        return kept.joined(separator: " ")
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let left = Array(a), right = Array(b)
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }
        var prev = Array(0...right.count)
        for i in 1...left.count {
            var current = [i] + Array(repeating: 0, count: right.count)
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(prev[j] + 1, current[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = current
        }
        return prev[right.count]
    }

    private static func easternDigit(_ value: UInt32) -> UInt32? {
        if (0x0660...0x0669).contains(value) { return 0x30 + (value - 0x0660) }
        if (0x06F0...0x06F9).contains(value) { return 0x30 + (value - 0x06F0) }
        return nil
    }

    private static func foldArabic(_ scalar: UnicodeScalar) -> UnicodeScalar {
        switch scalar.value {
        case 0x0622, 0x0623, 0x0625, 0x0671: return UnicodeScalar(0x0627)! // آ أ إ ٱ -> ا
        case 0x0649: return UnicodeScalar(0x064A)! // ى -> ي
        case 0x0629: return UnicodeScalar(0x0647)! // ة -> ه
        case 0x0624: return UnicodeScalar(0x0648)! // ؤ -> و
        case 0x0626: return UnicodeScalar(0x064A)! // ئ -> ي
        default: return scalar
        }
    }

    private static func canonicalizeToken(_ token: String) -> String {
        if let mapped = appAliases[token] ?? verbAliases[token] ?? numberWords[token] {
            return mapped
        }
        if token.hasPrefix("ال"), token.count > 3 {
            let rest = String(token.dropFirst(2))
            if let mapped = appAliases[rest] ?? verbAliases[rest] {
                return mapped
            }
        }
        return token
    }

    private static let appAliases: [String: String] = [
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
    ]

    private static let verbAliases: [String: String] = [
        "افتحلي": "افتح", "افتحى": "افتح", "فك": "افتح", "شغل": "افتح",
        "شغلي": "افتح", "open": "افتح",
        "خابر": "اتصل", "اتصلب": "اتصل", "دك": "اتصل", "رن": "اتصل",
        "call": "اتصل",
        "دز": "رساله", "ابعث": "رساله", "راسل": "رساله", "رساله": "رساله",
        "sms": "رساله", "message": "رساله",
        "دور": "ابحث", "دورلي": "ابحث", "بحث": "ابحث", "ابحثعن": "ابحث",
        "search": "ابحث",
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

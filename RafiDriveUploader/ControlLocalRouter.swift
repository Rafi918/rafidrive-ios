import Foundation
import UIKit

/// Tier-0 on-device router. High-confidence local actions run
/// immediately. Anything unrecognized, compound, or ambiguous
/// returns nil so the Kali agent receives the raw utterance.
enum ControlLocalRouter {
    enum Action: Equatable {
        case open(URL)
        case shortcut(String)
        case clipboard(String)
        case server(String)
    }

    struct Match: Equatable {
        let action: Action
        let spoken: String
        let risky: Bool
    }

    static func match(_ raw: String) -> Match? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Compound speech must not execute only the first half.
        if isCompound(text) { return nil }
        if let macro = ControlMacroStore.match(text) {
            return match(macro)
        }
        let normalized = ControlPhrase.stripFillers(ControlPhrase.normalize(text))
        return builtIn(normalized, original: text)
    }

    static func match(_ macro: ControlMacro) -> Match? {
        let payload = macro.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return nil }
        switch macro.kind {
        case .shortcut:
            return Match(action: .shortcut(payload),
                         spoken: "أشغّل الاختصار", risky: false)
        case .url:
            guard let url = allowedURL(payload) else { return nil }
            return Match(action: .open(url), spoken: "افتح", risky: false)
        case .server:
            return Match(action: .server(payload),
                         spoken: "أنفّذ الأمر", risky: isRisky(payload))
        }
    }

    @MainActor
    static func execute(_ match: Match) async -> (ok: Bool, line: String) {
        switch match.action {
        case .open(let url):
            let ok = await UIApplication.shared.open(url)
            return (ok, ok ? "تم الفتح على الجهاز" : "ما قدرت أفتح هذا الرابط")
        case .shortcut(let name):
            var components = URLComponents(string: "shortcuts://run-shortcut")
            components?.queryItems = [URLQueryItem(name: "name", value: name)]
            guard let url = components?.url else {
                return (false, "اسم الاختصار غير صالح")
            }
            let ok = await UIApplication.shared.open(url)
            return (ok, ok ? "شغّلت الاختصار" : "ما قدرت أشغّل الاختصار")
        case .clipboard(let value):
            UIPasteboard.general.string = value
            return (true, "نسخت النص")
        case .server:
            return (false, "هذا الأمر للخادم")
        }
    }

    static func isCompound(_ raw: String) -> Bool {
        let text = " " + ControlPhrase.normalize(raw) + " "
        let markers = [" وبعدين ", " ثم ", " وبعدها ", " بعدين ",
                       " and then ", " then "]
        if markers.contains(where: { text.contains($0) }) { return true }
        // «افتح يوتيوب وافتح واتساب»: two action verbs joined by و.
        let verbs = ["افتح", "اتصل", "رساله", "ابحث", "شغل"]
        let parts = text.components(separatedBy: " و ")
        guard parts.count >= 2 else { return false }
        let hits = parts.filter { part in
            verbs.contains { part.contains($0) }
        }
        return hits.count >= 2
    }

    static func isRisky(_ raw: String) -> Bool {
        let text = " " + ControlPhrase.normalize(raw) + " "
        let verbs = [" احذف ", " امسح ", " delete ", " ادفع ", " دفع ",
                     " pay ", " حول ", " تحويل "]
        return verbs.contains { text.contains($0) }
    }

    static func isConfirm(_ raw: String) -> Bool {
        let text = ControlPhrase.normalize(raw)
        return ["اكد", "نعم", "اي", "موافق", "yes", "confirm"].contains(text)
    }

    static func isDeny(_ raw: String) -> Bool {
        let text = ControlPhrase.normalize(raw)
        return ["لا", "الغاء", "الغي", "كنسل", "cancel", "no"].contains(text)
    }

    static func isCancel(_ raw: String) -> Bool {
        let text = ControlPhrase.normalize(raw)
        return ["الغي", "الغاء", "كنسل", "وقف الامر",
                "ايقاف الامر", "cancel", "abort"].contains(text)
    }

    static func stripWakeWord(_ raw: String, wakeWord: String) -> String? {
        let text = ControlPhrase.normalize(raw)
        let wake = ControlPhrase.normalize(wakeWord)
        guard !wake.isEmpty else { return raw }
        if text == wake || text == "يا \(wake)" { return "" }
        if text.hasPrefix(wake + " ") {
            return String(text.dropFirst(wake.count + 1))
        }
        if text.hasPrefix("يا \(wake) ") {
            return String(text.dropFirst(wake.count + 4))
        }
        return nil
    }

    // MARK: - Built-in phrases

    private static func builtIn(_ normalized: String, original: String) -> Match? {
        if let name = shortcutName(from: normalized, original: original) {
            return Match(action: .shortcut(name),
                         spoken: "أشغّل الاختصار", risky: false)
        }
        if normalized.hasPrefix("انسخ ") || normalized.hasPrefix("copy ") {
            let value = original.split(separator: " ", maxSplits: 1)
                .dropFirst().first.map(String.init) ?? ""
            guard !value.isEmpty else { return nil }
            return Match(action: .clipboard(value), spoken: "نسخت", risky: false)
        }
        if let search = searchMatch(normalized, original: original) {
            return search
        }
        if let url = phoneURL(normalized, scheme: "tel") {
            return Match(action: .open(url), spoken: "أتصل", risky: false)
        }
        if let url = phoneURL(normalized, scheme: "sms") {
            return Match(action: .open(url), spoken: "أفتح الرسائل", risky: false)
        }
        if let url = whatsappURL(normalized) {
            return Match(action: .open(url), spoken: "أفتح واتساب", risky: false)
        }
        if let url = mailURL(original) {
            return Match(action: .open(url), spoken: "أفتح البريد", risky: false)
        }
        if let opened = appOpen(normalized) {
            return opened
        }
        if let url = firstHTTPURL(in: original) {
            return Match(action: .open(url), spoken: "افتح الرابط", risky: false)
        }
        return nil
    }

    private static func shortcutName(from normalized: String,
                                     original: String) -> String? {
        let prefixes = ["افتح اختصارات ", "اختصار ", "run shortcut ", "shortcut "]
        for prefix in prefixes where normalized.hasPrefix(ControlPhrase.normalize(prefix))
            || normalized.hasPrefix(prefix) {
            let parts = original.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            let name = parts.dropFirst(normalized.hasPrefix("افتح") ? 2 : 1)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    private static func searchMatch(_ normalized: String, original: String) -> Match? {
        let prefixes = ["ابحث في يوتيوب ", "ابحث يوتيوب ", "يوتيوب ",
                        "ابحث في خرائط ", "خرائط ",
                        "ابحث ", "search "]
        for prefix in prefixes where normalized.hasPrefix(prefix) {
            let query = String(normalized.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespaces)
            guard query.count >= 2 else { continue }
            let encoded = query.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? query
            let urlString: String
            if prefix.contains("يوتيوب") {
                urlString = "https://www.youtube.com/results?search_query=\(encoded)"
            } else if prefix.contains("خرائط") {
                urlString = "maps://?q=\(encoded)"
            } else {
                urlString = "https://www.google.com/search?q=\(encoded)"
            }
            guard let url = URL(string: urlString) else { continue }
            return Match(action: .open(url), spoken: "أبحث", risky: false)
        }
        _ = original
        return nil
    }

    private static func phoneURL(_ normalized: String, scheme: String) -> URL? {
        let verb = scheme == "tel" ? "اتصل" : "رساله"
        guard normalized.hasPrefix(verb + " ") || normalized == verb else { return nil }
        let digits = normalized.filter(\.isNumber)
        guard digits.count >= 7, digits.count <= 16 else { return nil }
        return URL(string: "\(scheme):\(digits)")
    }

    private static func whatsappURL(_ normalized: String) -> URL? {
        guard normalized.contains("واتساب") else { return nil }
        let digits = normalized.filter(\.isNumber)
        if digits.count >= 7 {
            return URL(string: "whatsapp://send?phone=\(digits)")
        }
        if normalized == "افتح واتساب" || normalized == "واتساب" {
            return URL(string: "whatsapp://")
        }
        return nil
    }

    private static func mailURL(_ original: String) -> URL? {
        let normalized = ControlPhrase.normalize(original)
        guard normalized.contains("ايميل") || normalized.contains("بريد")
                || normalized.contains("mailto") || original.contains("@")
        else { return nil }
        if let at = original.split(whereSeparator: \.isWhitespace)
            .first(where: { $0.contains("@") }) {
            return URL(string: "mailto:\(at)")
        }
        return URL(string: "mailto:")
    }

    private static func appOpen(_ normalized: String) -> Match? {
        let table: [(needles: [String], url: String, spoken: String)] = [
            (["افتح يوتيوب", "يوتيوب"], "youtube://", "أفتح يوتيوب"),
            (["افتح واتساب", "واتساب"], "whatsapp://", "أفتح واتساب"),
            (["افتح خرائط", "خرائط"], "maps://", "أفتح الخرائط"),
            (["افتح سفاري", "سفاري"], "https://www.google.com", "أفتح سفاري"),
            (["افتح اعدادات", "اعدادات"],
             UIApplication.openSettingsURLString, "أفتح الإعدادات"),
            (["افتح اختصارات", "اختصارات"], "shortcuts://", "أفتح الاختصارات"),
            (["افتح انستغرام", "انستغرام"], "instagram://app", "أفتح إنستغرام"),
            (["افتح تليكرام", "تليكرام"], "tg://", "أفتح تيليغرام"),
            (["افتح تيكتوك", "تيكتوك"], "tiktok://", "أفتح تيك توك"),
        ]
        for row in table where row.needles.contains(normalized) {
            guard let url = URL(string: row.url) else { continue }
            return Match(action: .open(url), spoken: row.spoken, risky: false)
        }
        return nil
    }

    private static func firstHTTPURL(in text: String) -> URL? {
        for part in text.split(whereSeparator: \.isWhitespace) {
            let raw = String(part)
            if raw.hasPrefix("https://") || raw.hasPrefix("http://"),
               let url = URL(string: raw) {
                return url
            }
        }
        return nil
    }

    static func allowedURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased()
        else { return nil }
        let allowed: Set<String> = [
            "https", "http", "tel", "sms", "mailto", "maps", "youtube",
            "whatsapp", "shortcuts", "rafidrive", "instagram", "tg", "tiktok",
        ]
        guard allowed.contains(scheme) else { return nil }
        if scheme == "http" {
            guard let host = url.host,
                  ControlEndpointValidator.isPrivateHost(host) else { return nil }
        }
        return url
    }
}

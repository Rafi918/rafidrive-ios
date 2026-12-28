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
        if ControlRouting.isCompound(text) { return nil }
        if ControlRouting.hasNegation(text) { return nil }
        if let macro = ControlMacroStore.match(text) {
            return match(macro)
        }
        let parsed = ParsedUtterance.parse(text)
        let normalized = ControlPhrase.stripFillers(parsed.normalized)
        return builtIn(normalized, parsed: parsed)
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

    static func isCompound(_ raw: String) -> Bool { ControlRouting.isCompound(raw) }
    static func isRisky(_ raw: String) -> Bool { ControlRouting.isRisky(raw) }
    static func isConfirm(_ raw: String) -> Bool { ControlRouting.isConfirm(raw) }
    static func isDeny(_ raw: String) -> Bool { ControlRouting.isDeny(raw) }
    static func isCancel(_ raw: String) -> Bool { ControlRouting.isCancel(raw) }
    static func stripWakeWord(_ raw: String, wakeWord: String) -> String? {
        ControlRouting.stripWakeWord(raw, wakeWord: wakeWord)
    }

    // MARK: - Built-in phrases

    private static func builtIn(_ normalized: String, parsed: ParsedUtterance) -> Match? {
        if let name = shortcutName(normalized, parsed: parsed) {
            return Match(action: .shortcut(name),
                         spoken: "أشغّل الاختصار", risky: false)
        }
        if normalized.hasPrefix("انسخ ") || normalized.hasPrefix("copy ") {
            let value = parsed.rawPayload(afterNormalizedPrefix: "انسخ")
                ?? parsed.rawPayload(afterNormalizedPrefix: "copy")
                ?? ""
            guard !value.isEmpty else { return nil }
            return Match(action: .clipboard(value), spoken: "نسخت", risky: false)
        }
        if let search = searchMatch(normalized, parsed: parsed) {
            return search
        }
        if let url = phoneURL(normalized, parsed: parsed, scheme: "tel") {
            return Match(action: .open(url), spoken: "أتصل", risky: false)
        }
        if let url = phoneURL(normalized, parsed: parsed, scheme: "sms") {
            return Match(action: .open(url), spoken: "أفتح الرسائل", risky: false)
        }
        if let url = whatsappURL(normalized, parsed: parsed) {
            return Match(action: .open(url), spoken: "أفتح واتساب", risky: false)
        }
        if let url = mailURL(normalized, parsed: parsed) {
            return Match(action: .open(url), spoken: "أفتح البريد", risky: false)
        }
        if let opened = appOpen(normalized) {
            return opened
        }
        if let url = explicitHTTPURL(normalized, parsed: parsed) {
            return Match(action: .open(url), spoken: "افتح الرابط", risky: false)
        }
        return nil
    }

    private static func shortcutName(_ normalized: String,
                                     parsed: ParsedUtterance) -> String? {
        let prefixes = ["افتح اختصارات ", "اختصار ", "run shortcut ", "shortcut "]
        for prefix in prefixes {
            let folded = ControlPhrase.normalize(prefix)
            if normalized.hasPrefix(folded) || normalized.hasPrefix(prefix) {
                let value = parsed.rawPayload(afterNormalizedPrefix: folded)
                    ?? parsed.rawPayload(afterNormalizedPrefix: prefix)
                let name = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return name.isEmpty ? nil : name
            }
        }
        return nil
    }

    private static func searchMatch(_ normalized: String, parsed: ParsedUtterance) -> Match? {
        let prefixes = ["ابحث في يوتيوب ", "ابحث يوتيوب ",
                        "ابحث في خرائط ",
                        "ابحث ", "search "]
        for prefix in prefixes where normalized.hasPrefix(prefix) {
            let query = parsed.rawPayload(afterNormalizedPrefix: prefix)
                ?? String(normalized.dropFirst(prefix.count))
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 2 else { continue }
            let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? trimmed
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
        return nil
    }

    private static func phoneURL(_ normalized: String, parsed: ParsedUtterance,
                                 scheme: String) -> URL? {
        let verb = scheme == "tel" ? "اتصل" : "رساله"
        guard normalized.hasPrefix(verb + " ") else { return nil }
        let tokens = normalized.split(separator: " ").map(String.init)
        let phoneTokens = tokens.dropFirst().prefix(while: {
            $0.allSatisfy(\.isNumber) || $0.hasPrefix("+")
        })
        let digits = phoneTokens.joined().filter(\.isNumber)
        guard digits.count >= 7, digits.count <= 16 else { return nil }
        // Extra body text after the number is a compound/server request.
        if tokens.count > 1 + phoneTokens.count { return nil }
        _ = parsed
        return URL(string: "\(scheme):\(digits)")
    }

    private static func whatsappURL(_ normalized: String, parsed: ParsedUtterance) -> URL? {
        let openOnly: Set<String> = ["افتح واتساب", "واتساب"]
        if openOnly.contains(normalized) {
            return URL(string: "whatsapp://")
        }
        let verbs = ["رساله واتساب ", "افتح واتساب ", "دز واتساب "]
        guard verbs.contains(where: { normalized.hasPrefix(ControlPhrase.normalize($0)) })
                || normalized.hasPrefix("رساله ") && normalized.contains("واتساب")
        else { return nil }
        let digits = normalized.filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        _ = parsed
        return URL(string: "whatsapp://send?phone=\(digits)")
    }

    private static func mailURL(_ normalized: String, parsed: ParsedUtterance) -> URL? {
        let openMail: Set<String> = ["افتح بريد", "افتح الايميل", "افتح البريد"]
        if openMail.contains(normalized) {
            return URL(string: "mailto:")
        }
        guard normalized.hasPrefix("ارسل ايميل ")
                || normalized.hasPrefix("mailto ")
                || normalized.hasPrefix("بريد الى ") else { return nil }
        if let at = parsed.raw.split(whereSeparator: \.isWhitespace)
            .first(where: { $0.contains("@") }) {
            return URL(string: "mailto:\(at)")
        }
        return nil
    }

    private static func appOpen(_ normalized: String) -> Match? {
        let table: [(needles: [String], url: String, spoken: String)] = [
            (["افتح يوتيوب"], "youtube://", "أفتح يوتيوب"),
            (["افتح واتساب"], "whatsapp://", "أفتح واتساب"),
            (["افتح خرائط"], "maps://", "أفتح الخرائط"),
            (["افتح سفاري"], "https://www.google.com", "أفتح سفاري"),
            (["افتح اعدادات"],
             UIApplication.openSettingsURLString, "أفتح الإعدادات"),
            (["افتح اختصارات"], "shortcuts://", "أفتح الاختصارات"),
            (["افتح انستغرام"], "instagram://app", "أفتح إنستغرام"),
            (["افتح تليكرام"], "tg://", "أفتح تيليغرام"),
            (["افتح تيكتوك"], "tiktok://", "أفتح تيك توك"),
            (["افتح سناب"], "snapchat://", "أفتح سناب"),
        ]
        for row in table where row.needles.contains(normalized) {
            guard let url = URL(string: row.url) else { continue }
            return Match(action: .open(url), spoken: row.spoken, risky: false)
        }
        return nil
    }

    private static func explicitHTTPURL(_ normalized: String,
                                        parsed: ParsedUtterance) -> URL? {
        let prefixes = ["افتح ", "open "]
        guard prefixes.contains(where: { normalized.hasPrefix($0) }) else { return nil }
        for part in parsed.raw.split(whereSeparator: \.isWhitespace) {
            let raw = String(part)
            if raw.hasPrefix("https://") || raw.hasPrefix("http://"),
               let url = URL(string: raw) {
                if raw.hasPrefix("http://"), let host = url.host,
                   !ControlEndpointValidator.isPrivateHost(host) {
                    return nil
                }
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
            "snapchat",
        ]
        guard allowed.contains(scheme) else { return nil }
        if scheme == "http" {
            guard let host = url.host,
                  ControlEndpointValidator.isPrivateHost(host) else { return nil }
        }
        return url
    }
}

import Foundation

/// Operating profiles for voice Control. Persisted by the app in
/// UserDefaults; the policy itself is pure so tests can lock it.
enum ControlProfile: String, CaseIterable, Codable {
    case driving
    case silent
    case cautious

    var arabicLabel: String {
        switch self {
        case .driving: return "القيادة"
        case .silent: return "صامت"
        case .cautious: return "حذر"
        }
    }

    var speaksResults: Bool { self == .driving }
    var usesCountdownForMediumRisk: Bool { self != .cautious }
}

enum ControlRiskClass: String, Equatable {
    case none
    case medium
    case high
}

enum ControlLocalWord: String, Equatable {
    case stop
    case cancel
    case wait
    case resume
    case hush
}

enum ControlSteerKind: Equatable {
    case undo
    case replace(String)
}

enum ControlProfilePolicy {
    static func profile(fromVoice raw: String) -> ControlProfile? {
        let text = ControlPhrase.stripFillers(ControlPhrase.normalize(raw))
        switch text {
        case "وضع القياده", "وضع القيادة", "القياده", "driving", "driving mode":
            return .driving
        case "وضع صامت", "صامت", "silent", "silent mode":
            return .silent
        case "وضع حذر", "حذر", "cautious", "cautious mode":
            return .cautious
        default:
            if text.contains("وضع القياد") { return .driving }
            if text.contains("وضع صامت") { return .silent }
            if text.contains("وضع حذر") { return .cautious }
            return nil
        }
    }

    static func localWord(_ raw: String) -> ControlLocalWord? {
        let text = ControlPhrase.stripFillers(ControlPhrase.normalize(raw))
        let stop: Set<String> = ["وقف", "stop", "كافي", "خلص"]
        let cancel: Set<String> = ["الغي", "الغاء", "cancel", "لا"]
        let wait: Set<String> = ["بس", "انتظر", "wait", "hold"]
        let resume: Set<String> = ["كمل", "استمر", "continue", "resume"]
        let hush: Set<String> = ["اسكت", "سكر", "quiet", "hush", "shut up"]
        if stop.contains(text) { return .stop }
        if cancel.contains(text) { return .cancel }
        if wait.contains(text) { return .wait }
        if resume.contains(text) { return .resume }
        if hush.contains(text) { return .hush }
        return nil
    }

    static func riskClass(_ raw: String) -> ControlRiskClass {
        let tokens = Set(ControlPhrase.normalize(raw).split(separator: " ").map(String.init))
        let high: Set<String> = [
            "احذف", "امسح", "delete", "ادفع", "دفع", "pay", "حول", "تحويل",
            "اشتري", "شراء", "buy", "purchase",
        ]
        if !tokens.isDisjoint(with: high) { return .high }
        let medium: Set<String> = [
            "دز", "ارسل", "ابعث", "رساله", "send", "انشر", "post",
            "واتساب", "ايميل", "بريد", "sms", "message",
        ]
        if !tokens.isDisjoint(with: medium) { return .medium }
        return .none
    }

    /// High-risk irreversible actions always keep explicit confirmation.
    /// Medium-risk sends use a 3s countdown unless Cautious is on.
    static func gate(command: String, profile: ControlProfile) -> ControlRiskClass {
        let risk = riskClass(command)
        if risk == .high { return .high }
        if risk == .medium, profile == .cautious { return .high }
        return risk
    }

    static func shouldCountdown(command: String, profile: ControlProfile) -> Bool {
        gate(command: command, profile: profile) == .medium
            && profile.usesCountdownForMediumRisk
    }

    static func shouldConfirm(command: String, profile: ControlProfile) -> Bool {
        gate(command: command, profile: profile) == .high
    }

    static func steer(from raw: String) -> ControlSteerKind? {
        let parsed = ParsedUtterance.parse(raw)
        let text = ControlPhrase.stripFillers(parsed.normalized)
        if ["تراجع", "ارجع خطوه", "undo", "تراجع خطوه"].contains(text) {
            return .undo
        }
        let prefixes = ["لا ", "غير ل ", "بدل ", "لا افتح ", "steer "]
        for prefix in prefixes where text.hasPrefix(prefix) || parsed.normalized.hasPrefix(prefix) {
            let payload = parsed.rawPayload(afterNormalizedPrefix: prefix.trimmingCharacters(in: .whitespaces))
                ?? String(raw.drop(while: { $0 != " " }).dropFirst())
            let cleaned = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { return nil }
            if prefix.hasPrefix("لا") {
                return .replace(cleaned)
            }
            return .replace(cleaned)
        }
        if text.hasPrefix("لا ") {
            let rest = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : .replace(rest)
        }
        return nil
    }

    static func shouldSpeculateWarmup(_ partial: String) -> Bool {
        if localWord(partial) != nil { return false }
        if ControlRouting.isCancel(partial) || ControlRouting.isStopCommand(partial) {
            return false
        }
        let tokens = ControlPhrase.stripFillers(ControlPhrase.normalize(partial))
            .split(separator: " ")
            .map(String.init)
            .filter { $0.count >= 2 }
        guard tokens.count >= 2 else { return false }
        // Local app-open / clipboard phrases do not need Kali warmup.
        if tokens.first == "افتح" || tokens.first == "انسخ" { return false }
        return true
    }
}

/// Debounced, once-per-utterance speculative warmup gate.
struct SpeculativeWarmupGate: Equatable {
    var lastUtteranceKey: String = ""
    var warmedKeys: Set<String> = []
    var lastFire: Date = .distantPast
    let minimumInterval: TimeInterval

    init(minimumInterval: TimeInterval = 1.5) {
        self.minimumInterval = minimumInterval
    }

    mutating func shouldFire(partial: String, now: Date = Date()) -> Bool {
        guard ControlProfilePolicy.shouldSpeculateWarmup(partial) else { return false }
        let key = ControlPhrase.normalize(partial)
        lastUtteranceKey = key
        if warmedKeys.contains(key) { return false }
        if now.timeIntervalSince(lastFire) < minimumInterval { return false }
        warmedKeys.insert(key)
        lastFire = now
        return true
    }

    mutating func resetUtterance() {
        lastUtteranceKey = ""
    }
}

enum CountdownDecision: Equatable {
    case proceed
    case cancelled
}

enum CountdownPolicy {
    static let seconds = 3

    static func decide(cancelled: Bool, elapsed: TimeInterval) -> CountdownDecision? {
        if cancelled { return .cancelled }
        if elapsed >= TimeInterval(seconds) { return .proceed }
        return nil
    }
}

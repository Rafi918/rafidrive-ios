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

    /// StartControlIntent / Back Tap / Siri: open only, open + PTT, or
    /// open + continuous. Default keeps the previous open-tab behaviour.
    static var startControlBehavior: String {
        get { defaults.string(forKey: "control.startBehavior") ?? "open" }
        set { defaults.set(newValue, forKey: "control.startBehavior") }
    }

    static var profile: ControlProfile {
        get {
            ControlProfile(rawValue: defaults.string(forKey: "control.profile") ?? "")
                ?? .driving
        }
        set { defaults.set(newValue.rawValue, forKey: "control.profile") }
    }
}

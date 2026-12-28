import AVFoundation
import Foundation

/// Concise Arabic spoken feedback. Coordinated with the record
/// session: the recognizer ignores mic buffers while speaking so
/// TTS cannot feed back into the next command.
@MainActor
final class ControlVoiceFeedback: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = ControlVoiceFeedback()

    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?
    private var activeUtterance: AVSpeechUtterance?
    private var watchdog: Task<Void, Never>?

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    func speak(_ text: String) async {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ControlPrefs.ttsEnabled, !line.isEmpty else { return }
        stop()
        let spoken = concise(line)
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = AVSpeechSynthesisVoice(language: "ar-SA")
            ?? AVSpeechSynthesisVoice(language: "ar")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.preUtteranceDelay = 0.02
        utterance.postUtteranceDelay = 0.02
        activeUtterance = utterance
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.continuation = continuation
                self.synthesizer.speak(utterance)
                self.armWatchdog(for: utterance, text: spoken)
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        finish(matching: activeUtterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(matching: utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(matching: utterance) }
    }

    private func finish(matching utterance: AVSpeechUtterance?) {
        guard utterance == nil || utterance === activeUtterance else { return }
        watchdog?.cancel()
        watchdog = nil
        let pending = continuation
        continuation = nil
        activeUtterance = nil
        pending?.resume()
    }

    private func armWatchdog(for utterance: AVSpeechUtterance, text: String) {
        watchdog?.cancel()
        let timeout = min(12, max(2.5, Double(text.count) * 0.08))
        watchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.finish(matching: utterance)
        }
    }

    private func concise(_ text: String) -> String {
        if text.count <= 180 { return text }
        if let stop = text.firstIndex(of: ".") {
            return String(text[...stop])
        }
        return String(text.prefix(180))
    }
}

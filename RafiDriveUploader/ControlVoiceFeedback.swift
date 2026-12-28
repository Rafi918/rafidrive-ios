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

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    func speak(_ text: String) async {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ControlPrefs.ttsEnabled, !line.isEmpty else { return }
        stop()
        let utterance = AVSpeechUtterance(string: String(line.prefix(180)))
        utterance.voice = AVSpeechSynthesisVoice(language: "ar-SA")
            ?? AVSpeechSynthesisVoice(language: "ar")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.preUtteranceDelay = 0.02
        utterance.postUtteranceDelay = 0.02
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        finish()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    private func finish() {
        continuation?.resume()
        continuation = nil
    }
}

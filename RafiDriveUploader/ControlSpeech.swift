import AVFoundation
import Foundation
import Speech

/// Push-to-talk Arabic dictation (on-device where the system allows).
/// Iraqi dialect has no dedicated model; ar-SA is the closest and
/// MSA-izes his words — the transcript stays editable on screen and
/// typed input is always available as a fallback.
@MainActor
final class ControlSpeech: ObservableObject {
    @Published private(set) var transcript = ""
    @Published private(set) var isListening = false
    @Published private(set) var errorText: String?

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func requestPermissions() async -> Bool {
        let speechOK = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        guard speechOK else {
            errorText = "لا إذن للتعرّف على الصوت"
            return false
        }
        let micOK = await AVAudioApplication.requestRecordPermission()
        if !micOK { errorText = "لا إذن للميكروفون" }
        return micOK
    }

    func start() async {
        guard !isListening else { return }
        errorText = nil
        transcript = ""
        guard await requestPermissions() else { return }

        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "ar"))
        guard let recognizer, recognizer.isAvailable else {
            errorText = "التعرّف على الصوت غير متاح الآن — اكتب الأمر"
            return
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.record, mode: .measurement,
                                         options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorText = "تعذّر تشغيل الميكروفون"
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.request = request

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self] buffer, _ in
            self?.request?.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorText = "تعذّر تشغيل الميكروفون"
            teardown()
            return
        }
        isListening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if error != nil || result?.isFinal == true {
                    self.isListening = false
                }
            }
        }
    }

    /// Stops listening and returns the final transcript.
    @discardableResult
    func stop() -> String {
        let final = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        return final
    }

    func cancel() {
        transcript = ""
        teardown()
    }

    private func teardown() {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}

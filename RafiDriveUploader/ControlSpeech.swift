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
    private var autoStop: DispatchWorkItem?
    /// Continuous mode: emit each utterance after 1.4s of silence,
    /// keep listening until stopped. Stop words handled by session.
    var onUtterance: ((String) -> Void)?
    private(set) var continuous = false
    private var silenceTimer: DispatchWorkItem?
    private var lastEmitted = "" 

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

    func startContinuous() async {
        continuous = true
        await start()
        if !isListening { continuous = false }
    }

    func stopContinuous() {
        continuous = false
        silenceTimer?.cancel()
        teardown()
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

        // On-device ONLY: his spoken commands are private and must
        // never be streamed to a speech server. If ar-SA on-device
        // is unavailable, typed input is the fallback.
        guard recognizer.supportsOnDeviceRecognition else {
            errorText = "التعرّف على الجهاز غير متاح — اكتب الأمر"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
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
        autoStop?.cancel()
        let stopItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.teardown() }
        }
        autoStop = stopItem
        DispatchQueue.main.asyncAfter(deadline: .now() + (continuous ? 1800 : 90),
                                      execute: stopItem)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.transcript = String(
                        result.bestTranscription.formattedString.prefix(2000))
                    if self.continuous { self.armSilenceTimer() }
                }
                if error != nil || result?.isFinal == true {
                    if self.continuous {
                        self.restartRecognition()
                    } else {
                        self.isListening = false
                    }
                }
            }
        }
    }

    private func armSilenceTimer() {
        silenceTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.emitUtterance() }
        }
        silenceTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4,
                                      execute: item)
    }

    private func emitUtterance() {
        let text = transcript.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard continuous, !text.isEmpty, text != lastEmitted else {
            return
        }
        lastEmitted = text
        transcript = ""
        restartRecognition()
        onUtterance?(text)
    }

    private func restartRecognition() {
        guard continuous, audioEngine.isRunning,
              let recognizer else { return }
        task?.cancel()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        self.request = request
        task = recognizer.recognitionTask(with: request) {
            [weak self] result, error in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                if let result {
                    self.transcript = String(
                        result.bestTranscription.formattedString
                            .prefix(2000))
                    self.armSilenceTimer()
                }
                if error != nil { self.restartRecognition() }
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
        autoStop?.cancel()
        autoStop = nil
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

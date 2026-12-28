import AVFoundation
import Darwin
import Foundation
import Speech

/// Arabic dictation (on-device only). Iraqi dialect has no dedicated
/// model; ar-SA is the closest and MSA-izes his words — the
/// transcript stays visible/editable and typed input always works.
///
/// Two modes:
/// - Push-to-talk: hold, speak, release sends (`start`/`stop`).
/// - Continuous «وضع مستمر: احجي وينفّذ»: each utterance is emitted
///   after a configurable silence window, recognition restarts
///   immediately, and listening continues until the session stops it.
@MainActor
final class ControlSpeech: ObservableObject {
    @Published private(set) var transcript = ""
    @Published private(set) var isListening = false
    @Published private(set) var errorText: String?
    @Published private(set) var inputLevel: Float = 0

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    /// Tap thread and MainActor share this box. The request itself
    /// must never be read from a nonisolated method on this class.
    private let tapBox = TapBox()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var autoStop: DispatchWorkItem?
    var onUtterance: ((String) -> Void)?
    var onActivity: (() -> Void)?
    private(set) var continuous = false
    private var silenceTimer: DispatchWorkItem?
    private var restartTimer: DispatchWorkItem?
    private var generation = 0
    private var startGeneration = 0
    private var starting = false
    private var observers: [NSObjectProtocol] = []
    private var utteranceStarted: Date?
    /// While TTS is speaking the tap still measures level but does
    /// not feed the recognizer, so the spoken reply cannot become
    /// the next command.
    private(set) var capturePaused = false

    deinit {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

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
        teardown()
    }

    func start() async {
        guard !isListening, !starting else { return }
        starting = true
        startGeneration += 1
        let startGen = startGeneration
        defer { starting = false }
        errorText = nil
        transcript = ""
        guard await requestPermissions() else { return }
        guard startGen == startGeneration else { return }

        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "ar"))
        guard let recognizer, recognizer.isAvailable else {
            errorText = "التعرّف على الصوت غير متاح الآن — اكتب الأمر"
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            errorText = "التعرّف على الجهاز غير متاح — اكتب الأمر"
            return
        }

        do {
            try configureSession()
        } catch {
            errorText = "تعذّر تشغيل الميكروفون"
            return
        }
        observeAudioSession()

        guard installTapAndStartEngine() else {
            errorText = "تعذّر تشغيل الميكروفون"
            teardown()
            return
        }
        guard startGen == startGeneration else {
            teardown()
            return
        }
        isListening = true
        autoStop?.cancel()
        if !continuous {
            let stopItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.teardown() }
            }
            autoStop = stopItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 90,
                                          execute: stopItem)
        }
        beginRecognition()
    }

    private func configureSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(
            .playAndRecord, mode: .voiceChat,
            options: [.duckOthers, .defaultToSpeaker,
                      .allowBluetoothHFP])
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func installTapAndStartEngine() -> Bool {
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return false
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self] buffer, _ in
            self?.tapBox.append(buffer)
            let level = TapBox.rms(buffer)
            Task { @MainActor in
                self?.publishLevel(level)
            }
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
            return audioEngine.isRunning
        } catch {
            return false
        }
    }

    private func publishLevel(_ level: Float) {
        // Light smoothing so the meter feels live without 40 Hz UI churn.
        inputLevel = inputLevel * 0.55 + level * 0.45
    }

    func pauseCapture() {
        capturePaused = true
        tapBox.paused = true
        silenceTimer?.cancel()
    }

    func resumeCapture() {
        capturePaused = false
        tapBox.paused = false
        if continuous, audioEngine.isRunning {
            beginRecognition()
            isListening = true
        }
    }

    private func setTapRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        tapBox.request = request
        self.request = request
    }

    private func beginRecognition() {
        guard let recognizer else { return }
        generation += 1
        let gen = generation
        task?.cancel()
        request?.endAudio()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        setTapRequest(request)
        task = recognizer.recognitionTask(with: request) {
            [weak self] result, error in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handle(result: result, error: error)
            }
        }
    }

    private func handle(result: SFSpeechRecognitionResult?,
                        error: Error?) {
        if capturePaused { return }
        if let result {
            let text = String(
                result.bestTranscription.formattedString.prefix(2000))
            let changed = text != transcript
            transcript = text
            if continuous, !transcript.isEmpty, changed {
                if utteranceStarted == nil {
                    utteranceStarted = Date()
                }
                onActivity?()
                if let started = utteranceStarted,
                   Date().timeIntervalSince(started) > 8 {
                    emitUtterance()
                    return
                }
                armSilenceTimer()
            }
        }
        guard error != nil || result?.isFinal == true else { return }
        if continuous {
            if !transcript.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                emitUtterance()
            } else {
                scheduleRestart()
            }
        } else {
            isListening = false
        }
    }

    private func armSilenceTimer() {
        silenceTimer?.cancel()
        let timeout = ControlPrefs.silenceTimeout
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.emitUtterance() }
        }
        silenceTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout,
                                      execute: item)
    }

    private func emitUtterance() {
        let text = transcript.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard continuous, !text.isEmpty, !capturePaused else { return }
        silenceTimer?.cancel()
        utteranceStarted = nil
        transcript = ""
        beginRecognition()
        onUtterance?(text)
    }

    private func scheduleRestart() {
        guard continuous else { return }
        restartTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                if self.audioEngine.isRunning {
                    self.beginRecognition()
                } else {
                    self.restartEngine()
                }
            }
        }
        restartTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6,
                                      execute: item)
    }

    private func observeAudioSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                let type = (note.userInfo?[
                    AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init)
                if type == .began {
                    self.isListening = false
                } else if type == .ended {
                    self.restartEngine()
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                self.restartEngine()
            }
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                self.restartEngine()
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                self.restartEngine()
            }
        })
    }

    private func restartEngine() {
        guard continuous else { return }
        do {
            try configureSession()
        } catch {
            scheduleRestart()
            return
        }
        if audioEngine.isRunning { audioEngine.stop() }
        if installTapAndStartEngine() {
            isListening = true
            if !capturePaused { beginRecognition() }
        } else {
            scheduleRestart()
        }
    }

    @discardableResult
    func stop() -> String {
        startGeneration += 1
        let final = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        return final
    }

    func cancel() {
        startGeneration += 1
        transcript = ""
        teardown()
    }

    private func teardown() {
        generation += 1
        continuous = false
        capturePaused = false
        tapBox.paused = false
        utteranceStarted = nil
        inputLevel = 0
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        autoStop?.cancel()
        autoStop = nil
        silenceTimer?.cancel()
        silenceTimer = nil
        restartTimer?.cancel()
        restartTimer = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        setTapRequest(nil)
        task = nil
        isListening = false
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Audio-thread box: append + pause flag, no MainActor hop.
private final class TapBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SFSpeechAudioBufferRecognitionRequest?
    private var storedPaused = false

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return storedPaused }
        set { lock.lock(); storedPaused = newValue; lock.unlock() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let paused = storedPaused
        let request = stored
        lock.unlock()
        if !paused { request?.append(buffer) }
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let sample = channel[i]
            sum += sample * sample
        }
        return min(1, sqrt(sum / Float(count)) * 8)
    }
}

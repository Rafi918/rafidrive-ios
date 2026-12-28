import AVFoundation
import Darwin
import Foundation
import Speech

enum AudioState: Equatable {
    case idle
    case starting
    case listening
    case userPaused
    case speaking
    case interrupted
    case recovering
}

enum CaptureSuspendReason: Hashable {
    case user
    case tts
    case interruption
}

/// Arabic dictation (on-device only). Prefers ar-IQ when the OS lists
/// it and it supports on-device recognition, then ar-SA, then ar.
@MainActor
final class ControlSpeech: ObservableObject {
    @Published private(set) var transcript = ""
    @Published private(set) var isListening = false
    @Published private(set) var errorText: String?
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var audioState: AudioState = .idle

    private var audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private let tapBox = TapBox()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var autoStop: DispatchWorkItem?
    var onUtterance: ((String) -> Void)?
    var onPartial: ((String) -> Void)?
    var onActivity: (() -> Void)?
    private(set) var continuous = false
    private var silenceTimer: DispatchWorkItem?
    private var restartTimer: DispatchWorkItem?
    private var routeDebounce: DispatchWorkItem?
    private var generation = 0
    private var startGeneration = 0
    private var starting = false
    private var observers: [NSObjectProtocol] = []
    private var utteranceStarted: Date?
    private var lastPartialChange = Date.distantPast
    private var recoveryAttempts = 0
    private var suspendReasons: Set<CaptureSuspendReason> = []
    private var lastMeterPublish = Date.distantPast
    private var incompleteHold: String?
    private(set) var capturePaused = false
    var isCaptureActive: Bool { isListening && !capturePaused && audioState == .listening }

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
        startGeneration &+= 1
        continuous = false
        teardown()
    }

    func start() async {
        guard !isListening, !starting else { return }
        starting = true
        startGeneration += 1
        let startGen = startGeneration
        audioState = .starting
        defer { starting = false }
        errorText = nil
        transcript = ""
        incompleteHold = nil
        guard await requestPermissions() else {
            audioState = .idle
            return
        }
        guard startGen == startGeneration else { return }

        recognizer = Self.makeRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            errorText = "التعرّف على الصوت غير متاح الآن — اكتب الأمر"
            audioState = .idle
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            errorText = "التعرّف على الجهاز غير متاح — اكتب الأمر"
            audioState = .idle
            return
        }

        do {
            try configureSession()
        } catch {
            errorText = "تعذّر تشغيل الميكروفون"
            audioState = .idle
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
        audioState = .listening
        recoveryAttempts = 0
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

    private static func makeRecognizer() -> SFSpeechRecognizer? {
        let candidates = ["ar-IQ", "ar-SA", "ar"]
        for identifier in candidates {
            let locale = Locale(identifier: identifier)
            guard let recognizer = SFSpeechRecognizer(locale: locale) else { continue }
            if recognizer.isAvailable && recognizer.supportsOnDeviceRecognition {
                return recognizer
            }
        }
        return SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "ar"))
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
        let box = tapBox
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            box.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
            return audioEngine.isRunning
        } catch {
            return false
        }
    }

    func pauseCapture(reason: CaptureSuspendReason = .user) {
        suspendReasons.insert(reason)
        capturePaused = true
        tapBox.paused = true
        silenceTimer?.cancel()
        if reason == .user { audioState = .userPaused }
        if reason == .tts { audioState = .speaking }
        if reason == .interruption { audioState = .interrupted }
        isListening = reason == .user ? false : isListening
    }

    func resumeCapture(reason: CaptureSuspendReason = .user) {
        suspendReasons.remove(reason)
        guard suspendReasons.isEmpty else { return }
        capturePaused = false
        tapBox.paused = false
        if continuous, audioEngine.isRunning {
            beginRecognition()
            isListening = true
            audioState = .listening
        }
    }

    private func setTapRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        tapBox.retireAndReplace(request)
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
        request.contextualStrings = Self.contextualStrings()
        setTapRequest(request)
        task = recognizer.recognitionTask(with: request) {
            [weak self] result, error in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handle(result: result, error: error)
            }
        }
    }

    private static func contextualStrings() -> [String] {
        var values = [
            "رافي", "افتح واتساب", "افتح يوتيوب", "كافي", "الغي", "اكد",
            "واتساب", "يوتيوب", "سناب", "خرائط",
        ]
        values.append(contentsOf: ControlMacroStore.load().map(\.phrase))
        return Array(values.prefix(100))
    }

    private func handle(result: SFSpeechRecognitionResult?,
                        error: Error?) {
        publishMeterIfNeeded()
        if capturePaused { return }
        if let result {
            let text = String(
                result.bestTranscription.formattedString.prefix(2000))
            let changed = text != transcript
            transcript = text
            if continuous, !transcript.isEmpty, changed {
                lastPartialChange = Date()
                if utteranceStarted == nil {
                    utteranceStarted = Date()
                }
                onActivity?()
                onPartial?(text)
                if let started = utteranceStarted,
                   Date().timeIntervalSince(started) > 8 {
                    holdIncomplete("الجملة طويلة — كمّل أو أعد الأمر")
                    return
                }
                armSilenceTimer()
            }
        }
        guard error != nil || result?.isFinal == true else { return }
        if continuous {
            if error != nil, !transcript.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                holdIncomplete("ما اكتمل الكلام — أعد الأمر")
            } else if !transcript.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                emitUtterance()
            } else {
                scheduleRestart()
            }
        } else {
            isListening = false
        }
    }

    private func holdIncomplete(_ message: String) {
        incompleteHold = transcript
        errorText = message
        silenceTimer?.cancel()
        utteranceStarted = nil
        transcript = ""
        beginRecognition()
    }

    private func armSilenceTimer() {
        silenceTimer?.cancel()
        let timeout = adaptiveSilence()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.emitUtterance() }
        }
        silenceTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout,
                                      execute: item)
    }

    private func adaptiveSilence() -> TimeInterval {
        let text = ControlPhrase.normalize(transcript)
        if ControlLocalRouter.match(transcript) != nil { return 0.45 }
        if text.hasSuffix(" و") || text.hasSuffix(" بعدين") { return 1.3 }
        if text.filter(\.isNumber).count >= 7 { return 1.1 }
        return ControlPrefs.silenceTimeout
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
        recoveryAttempts += 1
        if recoveryAttempts > 6 {
            errorText = "تعذّر استعادة الميكروفون — أعد تشغيل الاستماع"
            audioState = .idle
            return
        }
        audioState = .recovering
        let delay = min(0.6 * pow(2.0, Double(recoveryAttempts - 1)), 8)
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                if self.audioEngine.isRunning {
                    self.beginRecognition()
                    self.audioState = .listening
                } else {
                    self.restartEngine()
                }
            }
        }
        restartTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay,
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
                    self.silenceTimer?.cancel()
                    self.transcript = ""
                    self.pauseCapture(reason: .interruption)
                    self.isListening = false
                } else if type == .ended {
                    let options = (note.userInfo?[
                        AVAudioSessionInterruptionOptionKey] as? UInt)
                        .flatMap(AVAudioSession.InterruptionOptions.init)
                    if options?.contains(.shouldResume) == true,
                       self.suspendReasons.contains(.interruption) {
                        self.resumeCapture(reason: .interruption)
                        self.restartEngine()
                    }
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.debounceRouteRestart()
            }
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.debounceRouteRestart()
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.continuous else { return }
                self.recreateEngine()
            }
        })
    }

    private func debounceRouteRestart() {
        guard continuous else { return }
        routeDebounce?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.restartEngine() }
        }
        routeDebounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    private func recreateEngine() {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine = AVAudioEngine()
        restartEngine()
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
            audioState = capturePaused ? audioState : .listening
            if !capturePaused { beginRecognition() }
            recoveryAttempts = 0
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

    /// Push-to-talk finalization: stop feeding audio, end the request,
    /// wait briefly for the recognizer's final result, then tear down.
    func finishPushToTalk() async -> String {
        startGeneration += 1
        tapBox.paused = true
        request?.endAudio()
        let deadline = Date().addingTimeInterval(0.3)
        var last = transcript
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if transcript != last { last = transcript }
        }
        let final = (transcript.isEmpty ? last : transcript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        return final
    }

    func cancel() {
        startGeneration += 1
        transcript = ""
        teardown()
    }

    private func publishMeterIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastMeterPublish) >= 0.055 else { return }
        lastMeterPublish = now
        let level = tapBox.latestLevel
        inputLevel = inputLevel * 0.55 + level * 0.45
    }

    private func teardown() {
        generation += 1
        continuous = false
        capturePaused = false
        suspendReasons = []
        tapBox.paused = false
        utteranceStarted = nil
        inputLevel = 0
        audioState = .idle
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
        routeDebounce?.cancel()
        routeDebounce = nil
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
    private var appending = false
    private(set) var latestLevel: Float = 0

    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return storedPaused }
        set { lock.lock(); storedPaused = newValue; lock.unlock() }
    }

    func retireAndReplace(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        stored = nil
        lock.unlock()
        // Do not call endAudio while an append is in flight.
        lock.lock()
        while appending {
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.001)
            lock.lock()
        }
        stored = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let paused = storedPaused
        let request = stored
        appending = true
        lock.unlock()
        latestLevel = Self.rms(buffer)
        if !paused { request?.append(buffer) }
        lock.lock()
        appending = false
        lock.unlock()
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

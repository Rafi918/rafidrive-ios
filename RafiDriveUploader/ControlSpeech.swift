import AVFoundation
import Foundation
import Speech

/// Arabic dictation (on-device only). Iraqi dialect has no dedicated
/// model; ar-SA is the closest and MSA-izes his words — the
/// transcript stays visible/editable and typed input always works.
///
/// Two modes:
/// - Push-to-talk: hold, speak, release sends (`start`/`stop`).
/// - Continuous «وضع مستمر: احجي وينفّذ»: each utterance is emitted
///   after 1.4s of silence, recognition restarts immediately, and
///   listening continues until the session stops it (stop word,
///   30s silence watchdog, or the button). The same command spoken
///   twice is emitted twice — no transcript dedupe.
@MainActor
final class ControlSpeech: ObservableObject {
    @Published private(set) var transcript = ""
    @Published private(set) var isListening = false
    @Published private(set) var errorText: String?

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    /// Written on the main actor, read from the audio tap thread.
    /// The lock is the only legal bridge: SFSpeech requests accept
    /// `append` off-main, but swapping the request without a lock
    /// races the tap.
    private let tapLock = NSLock()
    private var tapRequest: SFSpeechAudioBufferRecognitionRequest?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var autoStop: DispatchWorkItem?
    /// Continuous mode hooks, owned by ControlSession.
    var onUtterance: ((String) -> Void)?
    /// Fired on live speech so the 30s silence watchdog resets
    /// while he is actually talking, not only per utterance.
    var onActivity: (() -> Void)?
    private(set) var continuous = false
    private var silenceTimer: DispatchWorkItem?
    private var restartTimer: DispatchWorkItem?
    /// Bumped per recognition task and on teardown: callbacks from a
    /// cancelled task can never overwrite the live transcript,
    /// re-arm timers, or spawn a second restart.
    private var generation = 0
    /// Bumped on every start/stop so a slow permission prompt cannot
    /// leave the mic running after the finger already lifted.
    private var startGeneration = 0
    private var starting = false
    private var observers: [NSObjectProtocol] = []
    /// When the current utterance's first words landed: hard cap so
    /// speaker bleed / partial revisions can never hold an
    /// utterance hostage past the silence window.
    private var utteranceStarted: Date?

    deinit {
        // Last-resort mic release if the owner disappears without
        // teardown (should not happen now that ControlSession owns
        // this object, but a stuck recording session is worse).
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
        // On-device ONLY: his spoken commands are private and must
        // never be streamed to a speech server. If ar-SA on-device
        // is unavailable, typed input is the fallback.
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
            // Push-to-talk safety cap. Continuous mode is bounded by
            // the session's 30s silence watchdog + stop words, so no
            // silent self-teardown here.
            let stopItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.teardown() }
            }
            autoStop = stopItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 90,
                                          execute: stopItem)
        }
        beginRecognition()
    }

    /// playAndRecord + voiceChat: continuous mode must keep
    /// listening AFTER a command foregrounds YouTube. Re-applied
    /// after every interruption because iOS can drop the category.
    private func configureSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(
            .playAndRecord, mode: .voiceChat,
            options: [.duckOthers, .defaultToSpeaker,
                      .allowBluetoothHFP])
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
    }

    /// Hardware format can be 0 Hz before the session is active, or
    /// after a route change. Installing a tap with that format
    /// raises an Objective-C exception Swift cannot catch.
    private func installTapAndStartEngine() -> Bool {
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return false
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self] buffer, _ in
            self?.appendTap(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
            return audioEngine.isRunning
        } catch {
            return false
        }
    }

    nonisolated private func appendTap(_ buffer: AVAudioPCMBuffer) {
        tapLock.lock()
        let request = tapRequest
        tapLock.unlock()
        request?.append(buffer)
    }

    private func setTapRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        tapLock.lock()
        tapRequest = request
        tapLock.unlock()
        self.request = request
    }

    /// Starts one recognition task on the running engine. The tap
    /// always appends to `tapRequest`, so swapping the request is
    /// enough to segment utterances without stopping the engine.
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
        if let result {
            let text = String(
                result.bestTranscription.formattedString.prefix(2000))
            // Only a CHANGED transcript re-arms the 1.4s silence
            // timer: identical partial revisions (speaker bleed,
            // recognizer churn) used to postpone emission forever.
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
            // A finished/errored task must never kill the loop or
            // swallow a spoken command: emit what we have, else
            // restart after a beat (no tight error loop).
            if !transcript.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                emitUtterance()
            } else {
                scheduleRestart()
            }
        } else {
            // Recognition ended while the finger may still be down.
            // Keep the engine until stop()/cancel() so a late word
            // is not lost, but drop the listening flag so the UI
            // does not claim the recognizer is still live.
            isListening = false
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
        guard continuous, !text.isEmpty else { return }
        silenceTimer?.cancel()
        utteranceStarted = nil
        transcript = ""
        // Listen again first, then execute: the session chains
        // commands serially while recognition keeps running.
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

    /// YouTube playback / a call / route change interrupts the
    /// audio session and stops the engine; without this the loop
    /// looked alive («يسمعك») but heard nothing ever again.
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
                // Rebuild even if the engine still claims to run:
                // a route change can leave a tap on a dead format.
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
            beginRecognition()
        } else {
            scheduleRestart()
        }
    }

    /// Stops listening and returns the final transcript.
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
        utteranceStarted = nil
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

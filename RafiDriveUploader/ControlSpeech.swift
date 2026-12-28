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
    private var observers: [NSObjectProtocol] = []
    /// When the current utterance's first words landed: hard cap so
    /// speaker bleed / partial revisions can never hold an
    /// utterance hostage past the silence window.
    private var utteranceStarted: Date?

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
        // On-device ONLY: his spoken commands are private and must
        // never be streamed to a speech server. If ar-SA on-device
        // is unavailable, typed input is the fallback.
        guard recognizer.supportsOnDeviceRecognition else {
            errorText = "التعرّف على الجهاز غير متاح — اكتب الأمر"
            return
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            // playAndRecord + voiceChat: continuous mode must keep
            // listening AFTER a command foregrounds YouTube
            // (RafiDrive backgrounds; with the `audio` background
            // mode + an active record session iOS keeps us alive,
            // voiceChat echo-cancels the video audio so the mic
            // hears him, not the speaker). .record/.measurement
            // died on backgrounding — «المستمر مو مستمر»
            // (2026-12-28).
            try audioSession.setCategory(
                .playAndRecord, mode: .voiceChat,
                options: [.duckOthers, .defaultToSpeaker,
                          .allowBluetoothHFP])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorText = "تعذّر تشغيل الميكروفون"
            return
        }
        observeAudioSession()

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

    /// Starts one recognition task on the running engine. The tap
    /// always appends to `self.request`, so swapping the request is
    /// enough to segment utterances without stopping the engine.
    private func beginRecognition() {
        guard let recognizer else { return }
        generation += 1
        let gen = generation
        task?.cancel()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        self.request = request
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
                if type == .ended {
                    self.restartEngine()
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.continuous,
                      !self.audioEngine.isRunning else { return }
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
    }

    private func restartEngine() {
        guard continuous else { return }
        try? AVAudioSession.sharedInstance().setActive(
            true, options: .notifyOthersOnDeactivation)
        if !audioEngine.isRunning {
            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024,
                             format: format) { [weak self] buffer, _ in
                self?.request?.append(buffer)
            }
            audioEngine.prepare()
            try? audioEngine.start()
        }
        if audioEngine.isRunning {
            isListening = true
            beginRecognition()
        } else {
            scheduleRestart()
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
        request = nil
        task = nil
        isListening = false
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}

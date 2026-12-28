import Foundation
import UIKit

/// One control session: warmup overlaps dictation, then the command
/// goes to the Kali/relay endpoint. Shared so the tab, the App
/// Intents and the URL scheme all drive the same state.
@MainActor
final class ControlSession: ObservableObject {
    static let shared = ControlSession()

    @Published private(set) var state: ControlSessionState = .idle
    @Published private(set) var history: [ControlHistoryEntry] =
        ControlHistoryStore.load()
    /// Set by intents/URL scheme; the tab consumes it on appear.
    @Published var startRequested = false
    @Published private(set) var connectionLabel = "الخادم غير مفحوص"
    @Published private(set) var lastLatencyMs: Int?
    @Published private(set) var lastSTTMs: Int?
    @Published private(set) var lastNetworkMs: Int?
    @Published private(set) var timeline: [String] = []
    @Published private(set) var awaitingVoiceConfirm = false

    private let client = ControlAPIClient()
    /// Owned here so biometric lock / tab recreation cannot tear
    /// down continuous listening while the session is still active.
    let speech = ControlSpeech()
    private var sessionID = UUID().uuidString
    private var lastCommand = ""
    private var workTask: Task<Void, Never>?
    @Published private(set) var continuousActive = false
    private var silenceWatchdog: Task<Void, Never>?
    private var commandChain: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    /// Bumped when continuous mode stops: commands still queued
    /// behind a running one are dropped, never executed after كافي.
    private var continuousGeneration = 0
    private var wakeArmedUntil: Date?
    private var pendingConfirm: PendingConfirm?
    private var utteranceHeardAt: Date?
    static let stopWords: Set<String> = [
        "كافي", "خلص", "خلاص", "انتهى", "بس كافي", "بس خلص",
        "كافي خلص", "وقف الاستماع", "ايقاف الاستماع", "وقف"]

    private enum PendingConfirm {
        case local(command: String, source: String)
        case server(ControlConfirmation, command: String)
    }

    /// ASR output is never clean: strip punctuation/diacritics and
    /// match a stop word as the whole (short) utterance, so
    /// «كافي.» or «بس كافي» stop, but a real command that merely
    /// contains خلص mid-sentence still executes.
    static func isStopCommand(_ raw: String) -> Bool {
        let cleaned = ControlPhrase.normalize(raw)
        // Whole-utterance only. Matching the first/last word treated
        // «وقف الفيديو» as a stop command and swallowed a real order.
        return stopWords.contains(cleaned)
    }

    private init() {}

    /// AssistiveTouch long-press / Siri phrase entry point.
    func requestStart(source: String) {
        startRequested = true
        warmup(source: source)
    }

    /// Fire-and-forget warmup so reconnect overlaps his speech.
    func warmup(source: String) {
        guard ControlKeychain.isConfigured else {
            if !ControlPrefs.localRouterEnabled {
                state = .failed("افتح إعدادات التحكم وأدخل الرابط ورمز الاقتران أولاً")
            }
            return
        }
        sessionID = UUID().uuidString
        state = .warming
        note("يجهّز الاتصال")
        let id = sessionID
        workTask?.cancel()
        workTask = Task {
            do {
                _ = try await client.warmup(sessionID: id, source: source)
                if !Task.isCancelled, state == .warming {
                    state = .idle
                    connectionLabel = "الخادم جاهز"
                }
            } catch {
                if !Task.isCancelled {
                    connectionLabel = "الخادم غير متصل"
                    state = .failed(Self.friendly(error))
                }
            }
        }
    }

    func send(command raw: String, source: String = "tab") {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        workTask?.cancel()
        workTask = Task { _ = await self.dispatch(command: command, source: source) }
    }

    func replay(_ entry: ControlHistoryEntry) {
        send(command: entry.command, source: "replay")
    }

    @discardableResult
    private func answerConfirmation(_ confirmation: ControlConfirmation,
                                    approved: Bool) async -> Bool {
        state = .sending
        let id = sessionID
        let command = lastCommand
        do {
            let response = try await client.confirm(
                sessionID: id, confirmationID: confirmation.id,
                approved: approved)
            if approved {
                return await handle(response, command: command, source: "server")
            }
            let line = "توقف: إجراء لم تطلبه"
            record(command: command, outcome: line, succeeded: false,
                   source: "server")
            state = .done(line)
            await speak(line)
            return false
        } catch {
            if error is CancellationError { return false }
            record(command: command, outcome: Self.friendly(error),
                   succeeded: false, source: "server")
            state = .failed(Self.friendly(error))
            return false
        }
    }

    /// Continuous session: warmup once, then listen -> execute ->
    /// listen until a stop word or 30s of silence. Commands chain
    /// serially while recognition keeps running.
    func startContinuous(speech: ControlSpeech) {
        guard !continuousActive else { return }
        guard ControlKeychain.isConfigured || ControlPrefs.localRouterEnabled else {
            state = .failed("افتح إعدادات التحكم وأدخل الرابط ورمز الاقتران أولاً")
            return
        }
        continuousActive = true
        continuousGeneration += 1
        let generation = continuousGeneration
        if ControlKeychain.isConfigured { warmup(source: "continuous") }
        startKeepAlive()
        ControlNowPlaying.shared.onToggle = { [weak self] in
            guard let self else { return }
            if self.speech.isListening {
                self.speech.pauseCapture()
                ControlNowPlaying.shared.publish(listening: false)
            } else {
                self.speech.resumeCapture()
                ControlNowPlaying.shared.publish(listening: true)
            }
        }
        ControlNowPlaying.shared.onStop = { [weak self] in
            guard let self else { return }
            self.stopContinuous(speech: self.speech)
        }
        ControlNowPlaying.shared.activate()
        speech.onActivity = { [weak self, weak speech] in
            guard let self, let speech else { return }
            if self.utteranceHeardAt == nil { self.utteranceHeardAt = Date() }
            self.armSilenceWatchdog(speech: speech)
        }
        speech.onUtterance = { [weak self, weak speech] text in
            guard let self, let speech else { return }
            let clean = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if Self.isStopCommand(clean) {
                self.stopContinuous(speech: speech)
                self.state = .done("تمام، وقفت الاستماع")
                UINotificationFeedbackGenerator()
                    .notificationOccurred(.success)
                Task { await self.speak("وقفت الاستماع") }
                return
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self.armSilenceWatchdog(speech: speech)
            let previous = self.commandChain
            self.commandChain = Task { @MainActor in
                await previous?.value
                guard self.continuousActive,
                      generation == self.continuousGeneration else {
                    return
                }
                let succeeded = await self.dispatch(
                    command: clean, source: "continuous")
                UINotificationFeedbackGenerator().notificationOccurred(
                    succeeded ? .success : .error)
                if self.continuousActive {
                    self.armSilenceWatchdog(speech: speech)
                }
            }
        }
        armSilenceWatchdog(speech: speech)
        Task { @MainActor in
            await speech.startContinuous()
            if continuousActive, !speech.isListening {
                stopContinuous(speech: speech)
                state = .failed(speech.errorText
                    ?? "تعذّر تشغيل الاستماع — اكتب الأمر")
            }
        }
    }

    func stopContinuous(speech: ControlSpeech) {
        continuousActive = false
        continuousGeneration += 1
        silenceWatchdog?.cancel()
        keepAliveTask?.cancel()
        keepAliveTask = nil
        pendingConfirm = nil
        awaitingVoiceConfirm = false
        speech.onUtterance = nil
        speech.onActivity = nil
        speech.stopContinuous()
        ControlNowPlaying.shared.deactivate()
        ControlVoiceFeedback.shared.stop()
    }

    private func armSilenceWatchdog(speech: ControlSpeech) {
        silenceWatchdog?.cancel()
        silenceWatchdog = Task { @MainActor [weak self, weak speech] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, let speech, self.continuousActive,
                  !Task.isCancelled else { return }
            self.stopContinuous(speech: speech)
            self.state = .done("وقفت الاستماع لعدم وجود أوامر")
        }
    }

    @discardableResult
    func sendAndWait(command raw: String, source: String) async -> Bool {
        await dispatch(command: raw, source: source)
    }

    /// Stop button / barge-in: cancels local work and asks the
    /// server to cancel if it exposes `/control/cancel`.
    func stop() {
        workTask?.cancel()
        workTask = nil
        commandChain?.cancel()
        pendingConfirm = nil
        awaitingVoiceConfirm = false
        ControlVoiceFeedback.shared.stop()
        speech.resumeCapture()
        let id = sessionID
        Task { await client.cancelRemote(sessionID: id, commandID: nil) }
        state = .idle
        note("توقف")
    }

    func clearHistory() {
        history = []
        ControlHistoryStore.clear()
    }

    // MARK: - Dispatch

    @discardableResult
    private func dispatch(command raw: String, source: String) async -> Bool {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return false }
        let started = Date()
        if let heard = utteranceHeardAt {
            lastSTTMs = Int(Date().timeIntervalSince(heard) * 1000)
        }
        utteranceHeardAt = nil

        if ControlLocalRouter.isCancel(command), state.isBusy || awaitingVoiceConfirm {
            stop()
            await speak("لغيت الأمر")
            return false
        }

        if let pending = pendingConfirm {
            return await resolveConfirm(pending, utterance: command)
        }

        if ControlPrefs.wakeWordEnabled, source == "continuous" {
            if let stripped = ControlLocalRouter.stripWakeWord(
                command, wakeWord: ControlPrefs.wakeWord) {
                wakeArmedUntil = Date().addingTimeInterval(8)
                if stripped.isEmpty {
                    state = .listening
                    note("سمعتك، تفضل")
                    await speak("تفضل")
                    return true
                }
                command = stripped
            } else if let armed = wakeArmedUntil, armed > Date() {
                wakeArmedUntil = nil
            } else {
                note("تجاهلت كلام بدون كلمة الإيقاظ")
                return true
            }
        }

        lastCommand = command
        note("سمعت: \(command)")

        if ControlPrefs.voiceConfirmEnabled, ControlLocalRouter.isRisky(command),
           ControlLocalRouter.match(command) == nil {
            pendingConfirm = .local(command: command, source: source)
            awaitingVoiceConfirm = true
            state = .done("أمر حسّاس — گول أكّد أو لا")
            await speak("هذا أمر حساس. گول أكد أو لا")
            return true
        }

        if ControlPrefs.localRouterEnabled,
           let match = ControlLocalRouter.match(command) {
            if case .server(let rewritten) = match.action {
                return await sendToServer(rewritten, source: source, started: started)
            }
            if match.risky, ControlPrefs.voiceConfirmEnabled {
                pendingConfirm = .local(command: command, source: source)
                awaitingVoiceConfirm = true
                state = .done("أمر حسّاس — گول أكّد أو لا")
                await speak("هذا أمر حساس. گول أكد أو لا")
                return true
            }
            return await runLocal(match, command: command, started: started)
        }

        // Zero dead-ends: unrecognized / compound / open-ended speech
        // always goes to the Kali agent with the raw transcript.
        return await sendToServer(command, source: source, started: started)
    }

    private func resolveConfirm(_ pending: PendingConfirm,
                                utterance: String) async -> Bool {
        if ControlLocalRouter.isConfirm(utterance) {
            pendingConfirm = nil
            awaitingVoiceConfirm = false
            switch pending {
            case .local(let command, let source):
                if let match = ControlLocalRouter.match(command),
                   case .server = match.action {
                    return await sendToServer(command, source: source, started: Date())
                }
                if let match = ControlLocalRouter.match(command) {
                    return await runLocal(match, command: command, started: Date())
                }
                return await sendToServer(command, source: source, started: Date())
            case .server(let confirmation, _):
                return await answerConfirmation(confirmation, approved: true)
            }
        }
        if ControlLocalRouter.isDeny(utterance) || ControlLocalRouter.isCancel(utterance) {
            pendingConfirm = nil
            awaitingVoiceConfirm = false
            if case .server(let confirmation, _) = pending {
                return await answerConfirmation(confirmation, approved: false)
            }
            let line = "توقف: إجراء لم تطلبه"
            record(command: lastCommand, outcome: line, succeeded: false, source: "local")
            state = .done(line)
            await speak(line)
            return false
        }
        await speak("گول أكد أو لا")
        return true
    }

    private func runLocal(_ match: ControlLocalRouter.Match,
                          command: String, started: Date) async -> Bool {
        state = .sending
        note("تنفيذ محلي")
        let result = await ControlLocalRouter.execute(match)
        let total = Int(Date().timeIntervalSince(started) * 1000)
        lastLatencyMs = total
        lastNetworkMs = 0
        record(command: command, outcome: result.line, succeeded: result.ok,
               source: "local", latencyMs: total, sttMs: lastSTTMs, networkMs: 0)
        state = result.ok ? .done(result.line) : .failed(result.line)
        await speak(result.ok ? match.spoken : result.line)
        return result.ok
    }

    private func sendToServer(_ command: String, source: String,
                              started: Date) async -> Bool {
        guard ControlKeychain.isConfigured else {
            let line = "افتح إعدادات التحكم وأدخل الرابط ورمز الاقتران أولاً"
            record(command: command, outcome: line, succeeded: false, source: "server")
            state = .failed(line)
            await speak(line)
            return false
        }
        state = .sending
        note("يرسل للخادم")
        let networkStart = Date()
        do {
            let response = try await client.command(
                sessionID: sessionID, source: source, text: command,
                onRetry: { [weak self] _ in
                    Task { @MainActor in
                        if self?.state == .sending {
                            self?.state = .retrying
                        }
                    }
                })
            lastNetworkMs = Int(Date().timeIntervalSince(networkStart) * 1000)
            lastLatencyMs = Int(Date().timeIntervalSince(started) * 1000)
            return await handle(response, command: command, source: "server")
        } catch {
            if error is CancellationError { return false }
            lastNetworkMs = Int(Date().timeIntervalSince(networkStart) * 1000)
            lastLatencyMs = Int(Date().timeIntervalSince(started) * 1000)
            record(command: command, outcome: Self.friendly(error),
                   succeeded: false, source: "server",
                   latencyMs: lastLatencyMs, sttMs: lastSTTMs,
                   networkMs: lastNetworkMs)
            state = .failed(Self.friendly(error))
            connectionLabel = "الخادم غير متصل"
            await speak(Self.friendly(error))
            return false
        }
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { @MainActor [weak self] in
            var delay: UInt64 = 20_000_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, self.continuousActive, !Task.isCancelled else { return }
                guard ControlKeychain.isConfigured else { continue }
                if await self.client.health() {
                    self.connectionLabel = "الخادم جاهز"
                    delay = 20_000_000_000
                } else {
                    do {
                        _ = try await self.client.warmup(
                            sessionID: self.sessionID, source: "keepalive")
                        self.connectionLabel = "الخادم جاهز"
                        delay = 20_000_000_000
                    } catch {
                        self.connectionLabel = "يعيد الاتصال…"
                        delay = min(delay * 2, 60_000_000_000)
                    }
                }
            }
        }
    }

    // MARK: - Internals

    @discardableResult
    private func handle(_ response: ControlAPIClient.Response,
                        command: String, source: String) async -> Bool {
        if let confirmation = response.controlConfirmation {
            if confirmation.matchesExplicitCommand(command) {
                return await answerConfirmation(confirmation, approved: true)
            }
            if ControlPrefs.voiceConfirmEnabled {
                pendingConfirm = .server(confirmation, command: command)
                awaitingVoiceConfirm = true
                let line = "الخادم يطلب تأكيد — گول أكّد أو لا"
                state = .done(line)
                await speak(line)
                return true
            }
            return await answerConfirmation(confirmation, approved: false)
        }
        let message = response.displayLine
        record(command: command, outcome: message, succeeded: true,
               source: source, latencyMs: lastLatencyMs,
               sttMs: lastSTTMs, networkMs: lastNetworkMs)
        state = .done(message)
        connectionLabel = "الخادم جاهز"
        await speak(message)
        return true
    }

    private func record(command: String, outcome: String, succeeded: Bool,
                        source: String, latencyMs: Int? = nil,
                        sttMs: Int? = nil, networkMs: Int? = nil) {
        history.insert(ControlHistoryEntry(
            id: UUID(), date: Date(), command: command,
            outcome: outcome, succeeded: succeeded,
            latencyMs: latencyMs, source: source,
            sttMs: sttMs, networkMs: networkMs), at: 0)
        ControlHistoryStore.save(history)
        history = ControlHistoryStore.load()
    }

    private func note(_ line: String) {
        timeline.insert(line, at: 0)
        if timeline.count > 8 { timeline = Array(timeline.prefix(8)) }
    }

    private func speak(_ text: String) async {
        guard ControlPrefs.ttsEnabled else { return }
        speech.pauseCapture()
        await ControlVoiceFeedback.shared.speak(text)
        if continuousActive { speech.resumeCapture() }
    }

    nonisolated static func friendly(_ error: Error) -> String {
        if error is CancellationError { return "توقف" }
        return (error as? ControlAPIClient.APIError)?.errorDescription
            ?? "تعذّر التنفيذ، جرّب مرة ثانية"
    }
}

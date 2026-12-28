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
    @Published private(set) var countdownSeconds: Int?
    @Published private(set) var countdownPreview: String?
    @Published private(set) var lastConfidence: Double?
    @Published private(set) var lastScreenDigest: String?
    @Published private(set) var suggestedFollowups: [String] = []
    @Published var profile: ControlProfile = ControlPrefs.profile
    var appLocked = false

    private let client = ControlAPIClient()
    /// Owned here so biometric lock / tab recreation cannot tear
    /// down continuous listening while the session is still active.
    let speech = ControlSpeech()
    private var sessionID = UUID().uuidString
    private var lastCommand = ""
    private var warmupTask: Task<Void, Never>?
    private var workTask: Task<Void, Never>?
    @Published private(set) var continuousActive = false
    private var silenceWatchdog: Task<Void, Never>?
    private var commandChain: Task<Void, Never>?
    private var activeCommandTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    /// Bumped when continuous mode stops: commands still queued
    /// behind a running one are dropped, never executed after كافي.
    private var continuousGeneration = 0
    private var commandGeneration = 0
    private var wakeArmedUntil: Date?
    private var confirmArmedUntil: Date?
    private var pendingConfirm: PendingConfirm?
    private var utteranceHeardAt: Date?
    private var answeredConfirmations: Set<String> = []
    private var confirmationDepth = 0
    private var activeCommandID: String?
    private var executing = false
    private var warmupGate = SpeculativeWarmupGate()
    private var countdownTask: Task<Void, Never>?
    private var countdownCancelled = false
    private var pendingSteer = false
    private var previousSteerCommand: String?
    static let stopWords: Set<String> = [
        "كافي", "خلص", "خلاص", "انتهى", "انتهي", "بس كافي", "بس خلص",
        "كافي خلص", "وقف الاستماع", "ايقاف الاستماع", "وقف"]

    private enum PendingConfirm {
        case local(match: ControlLocalRouter.Match?, command: String, source: String)
        case server(ControlConfirmation, command: String)
    }

    private struct ExecutionContext {
        let sessionID: String
        let commandID: String
        let source: String
        let command: String
        let generation: Int
    }

    /// ASR output is never clean: strip punctuation/diacritics and
    /// match a stop word as the whole (short) utterance, so
    /// «كافي.» or «بس كافي» stop, but a real command that merely
    /// contains خلص mid-sentence still executes.
    static func isStopCommand(_ raw: String) -> Bool {
        // Whole-utterance only. Matching the first/last word treated
        // «وقف الفيديو» as a stop command and swallowed a real order.
        ControlRouting.isStopCommand(raw)
    }

    private init() {
        ControlHistoryStore.onChange = { [weak self] entries in
            self?.history = entries
        }
    }

    /// AssistiveTouch long-press / Siri phrase entry point.
    func requestStart(source: String) {
        startRequested = true
        warmup(source: source)
    }

    /// Fire-and-forget warmup so reconnect overlaps his speech.
    /// Does not share `workTask` with command dispatch.
    func warmup(source: String) {
        guard ControlKeychain.isConfigured else {
            if !ControlPrefs.localRouterEnabled {
                state = .failed("افتح إعدادات التحكم وأدخل الرابط ورمز الاقتران أولاً")
            }
            return
        }
        if warmupTask != nil, state == .warming { return }
        let id = sessionID
        if state != .sending && state != .retrying && state != .listening {
            state = .warming
        }
        note("يجهّز الاتصال")
        warmupTask = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.client.warmup(sessionID: id, source: source)
                guard !Task.isCancelled, id == self.sessionID else { return }
                if self.state == .warming { self.state = .idle }
                self.connectionLabel = "الخادم جاهز"
            } catch {
                guard !Task.isCancelled, id == self.sessionID else { return }
                self.connectionLabel = "الخادم غير متصل"
                if self.state == .warming {
                    self.state = .failed(Self.friendly(error))
                }
            }
            self.warmupTask = nil
        }
    }

    func send(command raw: String, source: String = "tab") {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        workTask?.cancel()
        commandGeneration += 1
        let generation = commandGeneration
        workTask = Task { _ = await self.dispatch(command: command, source: source, generation: generation) }
    }

    func replay(_ entry: ControlHistoryEntry) {
        send(command: entry.command, source: "replay")
    }

    @discardableResult
    private func answerConfirmation(_ confirmation: ControlConfirmation,
                                    approved: Bool,
                                    context: ExecutionContext) async -> Bool {
        if answeredConfirmations.contains(confirmation.id) { return false }
        answeredConfirmations.insert(confirmation.id)
        confirmationDepth += 1
        defer { confirmationDepth -= 1 }
        guard confirmationDepth <= 3 else {
            let line = "توقف: إجراء لم تطلبه"
            record(command: context.command, outcome: line, succeeded: false, source: "server")
            state = .done(line)
            await speak(line)
            return false
        }
        state = .sending
        do {
            let response = try await client.confirm(
                sessionID: context.sessionID, confirmationID: confirmation.id,
                approved: approved)
            guard isCurrent(context) else { return false }
            if approved {
                return await handle(response, context: context)
            }
            let line = "توقف: إجراء لم تطلبه"
            record(command: context.command, outcome: line, succeeded: false,
                   source: "server")
            state = .done(line)
            await speak(line)
            return false
        } catch {
            if error is CancellationError { return false }
            guard isCurrent(context) else { return false }
            record(command: context.command, outcome: Self.friendly(error),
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
        ControlNowPlaying.shared.onPlay = { [weak self] in
            guard let self else { return }
            self.speech.resumeCapture()
            ControlNowPlaying.shared.publish(listening: true)
        }
        ControlNowPlaying.shared.onPause = { [weak self] in
            guard let self else { return }
            self.speech.pauseCapture(reason: .user)
            ControlNowPlaying.shared.publish(listening: false)
        }
        ControlNowPlaying.shared.onToggle = { [weak self] in
            guard let self else { return }
            if self.speech.isCaptureActive {
                self.speech.pauseCapture(reason: .user)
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
        speech.onPartial = { [weak self] partial in
            self?.considerSpeculativeWarmup(partial)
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
            if self.awaitingVoiceConfirm == false, self.countdownSeconds == nil,
               self.handleImmediateLocalWord(clean) { return }
            if ControlLocalRouter.isCancel(clean) || ControlProfilePolicy.localWord(clean) == .cancel {
                self.bargeInCancel()
                return
            }
            if self.countdownSeconds != nil,
               ControlLocalRouter.isDeny(clean) || ControlProfilePolicy.localWord(clean) == .cancel {
                self.cancelCountdown()
                self.bargeInCancel()
                return
            }
            if self.executing, let steer = ControlProfilePolicy.steer(from: clean) {
                self.applySteer(steer)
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
                self.commandGeneration += 1
                let succeeded = await self.dispatch(
                    command: clean, source: "continuous",
                    generation: self.commandGeneration)
                UINotificationFeedbackGenerator().notificationOccurred(
                    succeeded ? .success : .error)
                if self.continuousActive {
                    self.armSilenceWatchdog(speech: speech)
                }
            }
        }
        armSilenceWatchdog(speech: speech)
        startupTask?.cancel()
        startupTask = Task { @MainActor in
            await speech.startContinuous()
            guard !Task.isCancelled, generation == self.continuousGeneration else { return }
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
        commandGeneration += 1
        silenceWatchdog?.cancel()
        keepAliveTask?.cancel()
        keepAliveTask = nil
        startupTask?.cancel()
        startupTask = nil
        commandChain?.cancel()
        commandChain = nil
        activeCommandTask?.cancel()
        activeCommandTask = nil
        pendingConfirm = nil
        awaitingVoiceConfirm = false
        wakeArmedUntil = nil
        confirmArmedUntil = nil
        utteranceHeardAt = nil
        speech.onUtterance = nil
        speech.onPartial = nil
        speech.onActivity = nil
        cancelCountdown()
        speech.stopContinuous()
        ControlNowPlaying.shared.deactivate()
        ControlVoiceFeedback.shared.stop()
        setIdleTimerDisabled(false)
    }

    private func bargeInCancel() {
        cancelCountdown()
        commandGeneration += 1
        commandChain?.cancel()
        commandChain = nil
        activeCommandTask?.cancel()
        workTask?.cancel()
        pendingConfirm = nil
        awaitingVoiceConfirm = false
        confirmArmedUntil = nil
        ControlVoiceFeedback.shared.stop()
        speech.resumeCapture()
        let id = sessionID
        let commandID = activeCommandID
        Task { await client.cancelRemote(sessionID: id, commandID: commandID) }
        state = .done("لغيت الأمر")
        note("إلغاء فوري")
        Task { await speak("لغيت الأمر") }
    }

    private func armSilenceWatchdog(speech: ControlSpeech) {
        silenceWatchdog?.cancel()
        silenceWatchdog = Task { @MainActor [weak self, weak speech] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, let speech, self.continuousActive,
                  !Task.isCancelled else { return }
            if self.executing || self.awaitingVoiceConfirm
                || ControlVoiceFeedback.shared.isSpeaking {
                self.armSilenceWatchdog(speech: speech)
                return
            }
            self.stopContinuous(speech: speech)
            self.state = .done("وقفت الاستماع لعدم وجود أوامر")
        }
    }

    @discardableResult
    func sendAndWait(command raw: String, source: String) async -> Bool {
        commandGeneration += 1
        return await dispatch(command: raw, source: source, generation: commandGeneration)
    }

    /// Stop button / barge-in: cancels local work and asks the
    /// server to cancel if it exposes `/control/cancel`.
    func stop() {
        bargeInCancel()
        state = .idle
        note("توقف")
    }

    func lockInterrupted() {
        if continuousActive { stopContinuous(speech: speech) }
        stop()
        wakeArmedUntil = nil
        confirmArmedUntil = nil
        pendingConfirm = nil
        awaitingVoiceConfirm = false
    }

    func clearHistory() {
        history = []
        ControlHistoryStore.clear()
    }

    // MARK: - Dispatch

    @discardableResult
    private func dispatch(command raw: String, source: String, generation: Int) async -> Bool {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return false }
        let started = Date()
        if let heard = utteranceHeardAt {
            lastSTTMs = Int(Date().timeIntervalSince(heard) * 1000)
        }
        utteranceHeardAt = nil
        executing = true
        setIdleTimerDisabled(true)
        defer {
            executing = false
            setIdleTimerDisabled(false)
        }

        if pendingConfirm == nil, countdownSeconds == nil,
           handleImmediateLocalWord(command) { return true }
        if countdownSeconds != nil,
           ControlProfilePolicy.localWord(command) == .cancel
            || ControlLocalRouter.isCancel(command)
            || ControlLocalRouter.isDeny(command) {
            cancelCountdown()
            bargeInCancel()
            return false
        }

        if ControlLocalRouter.isCancel(command) || ControlProfilePolicy.localWord(command) == .cancel,
           state.isBusy || awaitingVoiceConfirm || executing || countdownSeconds != nil {
            bargeInCancel()
            return false
        }

        if executing, let steer = ControlProfilePolicy.steer(from: command) {
            applySteer(steer)
            return true
        }

        if let switched = ControlProfilePolicy.profile(fromVoice: command) {
            setProfile(switched)
            state = .done("الوضع: \(switched.arabicLabel)")
            await speak("وضع \(switched.arabicLabel)")
            return true
        }

        if let pending = pendingConfirm {
            return await resolveConfirm(pending, utterance: command, generation: generation)
        }

        if ControlPrefs.wakeWordEnabled, source == "continuous" {
            if let stripped = ControlLocalRouter.stripWakeWord(
                command, wakeWord: ControlPrefs.wakeWord) {
                if stripped.isEmpty {
                    wakeArmedUntil = Date().addingTimeInterval(8)
                    state = .listening
                    note("سمعتك، تفضل")
                    await speak("تفضل")
                    return true
                }
                // Wake + full command consumes authorization immediately.
                wakeArmedUntil = nil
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
        let context = ExecutionContext(
            sessionID: sessionID,
            commandID: UUID().uuidString,
            source: source,
            command: command,
            generation: generation)
        activeCommandID = context.commandID

        let resolved = resolveAction(command)
        if requiresConfirmation(resolved, command: command)
            || ControlProfilePolicy.shouldConfirm(command: command, profile: profile) {
            pendingConfirm = .local(match: resolved.match, command: resolved.payload, source: source)
            awaitingVoiceConfirm = true
            confirmArmedUntil = Date().addingTimeInterval(12)
            state = .done("أمر حسّاس — گول أكّد أو لا")
            await speak("هذا أمر حساس. گول أكد أو لا")
            return false
        }
        if ControlProfilePolicy.shouldCountdown(command: command, profile: profile) {
            return await runCountdown(resolved, context: context, started: started)
        }
        return await execute(resolved, context: context, started: started)
    }

    private struct ResolvedAction {
        var match: ControlLocalRouter.Match?
        var payload: String
        var sendToServer: Bool
    }

    private func resolveAction(_ command: String) -> ResolvedAction {
        if ControlPrefs.localRouterEnabled,
           let match = ControlLocalRouter.match(command) {
            if case .server(let rewritten) = match.action {
                return ResolvedAction(match: match, payload: rewritten, sendToServer: true)
            }
            return ResolvedAction(match: match, payload: command, sendToServer: false)
        }
        return ResolvedAction(match: nil, payload: command, sendToServer: true)
    }

    private func requiresConfirmation(_ action: ResolvedAction, command: String) -> Bool {
        guard ControlPrefs.voiceConfirmEnabled else { return false }
        if let match = action.match, match.risky { return true }
        if action.match == nil, ControlLocalRouter.isRisky(command) { return true }
        return false
    }

    private func execute(_ action: ResolvedAction, context: ExecutionContext,
                         started: Date) async -> Bool {
        if action.sendToServer {
            return await sendToServer(action.payload, context: context, started: started)
        }
        if let match = action.match {
            return await runLocal(match, command: context.command, started: started)
        }
        return await sendToServer(context.command, context: context, started: started)
    }

    private func resolveConfirm(_ pending: PendingConfirm,
                                utterance: String,
                                generation: Int) async -> Bool {
        if let until = confirmArmedUntil, until < Date() {
            pendingConfirm = nil
            awaitingVoiceConfirm = false
            await speak("انتهى وقت التأكيد")
            return false
        }
        if ControlLocalRouter.isConfirm(utterance) {
            pendingConfirm = nil
            awaitingVoiceConfirm = false
            confirmArmedUntil = nil
            switch pending {
            case .local(let match, let command, let source):
                let context = ExecutionContext(
                    sessionID: sessionID, commandID: UUID().uuidString,
                    source: source, command: command, generation: generation)
                if let match {
                    if case .server(let rewritten) = match.action {
                        return await sendToServer(rewritten, context: context, started: Date())
                    }
                    return await runLocal(match, command: command, started: Date())
                }
                return await sendToServer(command, context: context, started: Date())
            case .server(let confirmation, let command):
                let context = ExecutionContext(
                    sessionID: sessionID, commandID: UUID().uuidString,
                    source: "server", command: command, generation: generation)
                return await answerConfirmation(confirmation, approved: true, context: context)
            }
        }
        if ControlLocalRouter.isDeny(utterance) || ControlLocalRouter.isCancel(utterance) {
            pendingConfirm = nil
            awaitingVoiceConfirm = false
            confirmArmedUntil = nil
            if case .server(let confirmation, let command) = pending {
                let context = ExecutionContext(
                    sessionID: sessionID, commandID: UUID().uuidString,
                    source: "server", command: command, generation: generation)
                return await answerConfirmation(confirmation, approved: false, context: context)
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

    private func sendToServer(_ command: String, context: ExecutionContext,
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
                sessionID: context.sessionID, source: context.source, text: command,
                commandID: context.commandID,
                steer: pendingSteer,
                previousCommand: previousSteerCommand,
                onRetry: { [weak self] _ in
                    Task { @MainActor in
                        if self?.state == .sending {
                            self?.state = .retrying
                        }
                    }
                })
            guard isCurrent(context) else { return false }
            lastNetworkMs = Int(Date().timeIntervalSince(networkStart) * 1000)
            lastLatencyMs = Int(Date().timeIntervalSince(started) * 1000)
            return await handle(response, context: context)
        } catch {
            if error is CancellationError { return false }
            guard isCurrent(context) else { return false }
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
                if self.executing { continue }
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
                        context: ExecutionContext) async -> Bool {
        guard isCurrent(context) else { return false }
        if let confirmation = response.controlConfirmation {
            if confirmation.matchesExplicitCommand(context.command) {
                return await answerConfirmation(confirmation, approved: true, context: context)
            }
            if ControlPrefs.voiceConfirmEnabled {
                pendingConfirm = .server(confirmation, command: context.command)
                awaitingVoiceConfirm = true
                confirmArmedUntil = Date().addingTimeInterval(12)
                let line = "الخادم يطلب تأكيد — گول أكّد أو لا"
                state = .done(line)
                await speak(line)
                return false
            }
            return await answerConfirmation(confirmation, approved: false, context: context)
        }
        let message = response.displayLine
        lastConfidence = response.rich.confidence
        lastScreenDigest = response.rich.screenDigest
        suggestedFollowups = response.rich.suggestedFollowups ?? []
        record(command: context.command, outcome: message, succeeded: true,
               source: context.source, latencyMs: lastLatencyMs,
               sttMs: lastSTTMs, networkMs: lastNetworkMs)
        state = .done(message)
        connectionLabel = "الخادم جاهز"
        pendingSteer = false
        previousSteerCommand = nil
        publishLiveStatus("انتهى")
        ControlFollowUpNotifier.post(result: message, profile: profile)
        await speak(message)
        return true
    }

    private func isCurrent(_ context: ExecutionContext) -> Bool {
        context.generation == commandGeneration && context.sessionID == sessionID
    }

    private func record(command: String, outcome: String, succeeded: Bool,
                        source: String, latencyMs: Int? = nil,
                        sttMs: Int? = nil, networkMs: Int? = nil) {
        ControlHistoryStore.append(ControlHistoryEntry(
            id: UUID(), date: Date(), command: command,
            outcome: outcome, succeeded: succeeded,
            latencyMs: latencyMs, source: source,
            sttMs: sttMs, networkMs: networkMs))
        history = ControlHistoryStore.snapshot()
    }

    private func note(_ line: String) {
        timeline.insert(line, at: 0)
        if timeline.count > 8 { timeline = Array(timeline.prefix(8)) }
    }

    private func speak(_ text: String) async {
        guard ControlPrefs.ttsEnabled, profile.speaksResults else { return }
        speech.pauseCapture(reason: .tts)
        await ControlVoiceFeedback.shared.speak(text)
        if continuousActive { speech.resumeCapture(reason: .tts) }
    }

    func setProfile(_ value: ControlProfile) {
        profile = value
        ControlPrefs.profile = value
        if value == .silent {
            ControlVoiceFeedback.shared.stop()
        }
    }

    func cancelCountdown() {
        countdownCancelled = true
        countdownTask?.cancel()
        countdownTask = nil
        countdownSeconds = nil
        countdownPreview = nil
    }

    func handleNotificationFollowUp(_ text: String) {
        if AutoBackupStore.biometricLock && appLocked {
            state = .failed("التطبيق مقفول")
            return
        }
        send(command: text, source: "notification")
    }

    private func considerSpeculativeWarmup(_ partial: String) {
        guard ControlKeychain.isConfigured else { return }
        guard warmupGate.shouldFire(partial: partial) else { return }
        warmup(source: "partial")
    }

    @discardableResult
    private func handleImmediateLocalWord(_ raw: String) -> Bool {
        guard let word = ControlProfilePolicy.localWord(raw) else { return false }
        switch word {
        case .stop:
            if continuousActive { stopContinuous(speech: speech) }
            bargeInCancel()
            state = .done("وقفت")
        case .cancel:
            bargeInCancel()
        case .wait:
            speech.pauseCapture(reason: .user)
            state = .listening
            note("منتظر")
        case .resume:
            speech.resumeCapture(reason: .user)
            state = .listening
        case .hush:
            ControlVoiceFeedback.shared.stop()
            speech.resumeCapture(reason: .tts)
        }
        return true
    }

    private func applySteer(_ steer: ControlSteerKind) {
        let previous = lastCommand
        bargeInCancel()
        pendingSteer = true
        previousSteerCommand = previous
        switch steer {
        case .undo:
            send(command: "تراجع عن: \(previous)", source: "steer")
        case .replace(let next):
            send(command: next, source: "steer")
        }
    }

    private func runCountdown(_ action: ResolvedAction, context: ExecutionContext,
                              started: Date) async -> Bool {
        countdownCancelled = false
        countdownPreview = action.payload
        publishLiveStatus("ينفّذ بعد ٣ ثوانٍ: \(action.payload)")
        for remaining in stride(from: CountdownPolicy.seconds, through: 1, by: -1) {
            countdownSeconds = remaining
            state = .done("إرسال خلال \(remaining) — إلغاء أو گول الغي")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if countdownCancelled || !isCurrent(context) {
                cancelCountdown()
                state = .done("ألغيت الإرسال")
                return false
            }
        }
        countdownSeconds = nil
        countdownPreview = nil
        return await execute(action, context: context, started: started)
    }

    private func publishLiveStatus(_ status: String) {
        ControlNowPlaying.shared.publish(
            listening: speech.isCaptureActive, status: status)
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = disabled
    }

    nonisolated static func friendly(_ error: Error) -> String {
        if error is CancellationError { return "توقف" }
        return (error as? ControlAPIClient.APIError)?.errorDescription
            ?? "تعذّر التنفيذ، جرّب مرة ثانية"
    }
}

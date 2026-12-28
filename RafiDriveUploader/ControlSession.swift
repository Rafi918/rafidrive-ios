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

    private let client = ControlAPIClient()
    private var sessionID = UUID().uuidString
    private var lastCommand = ""
    private var workTask: Task<Void, Never>?
    @Published private(set) var continuousActive = false
    private var silenceWatchdog: Task<Void, Never>?
    private var commandChain: Task<Void, Never>?
    /// Bumped when continuous mode stops: commands still queued
    /// behind a running one are dropped, never executed after كافي.
    private var continuousGeneration = 0
    static let stopWords: Set<String> = [
        "كافي", "خلص", "خلاص", "انتهى", "بس كافي", "بس خلص",
        "كافي خلص", "وقف الاستماع", "إيقاف الاستماع", "وقف"]

    /// ASR output is never clean: strip punctuation/diacritics and
    /// match a stop word as the whole (short) utterance, so
    /// «كافي.» or «بس كافي» stop, but a real command that merely
    /// contains خلص mid-sentence still executes.
    static func isStopCommand(_ raw: String) -> Bool {
        let scalars = raw.unicodeScalars.filter {
            !(0x064B...0x0652).contains($0.value) && $0.value != 0x0640
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if stopWords.contains(cleaned) { return true }
        let words = cleaned.split(separator: " ").map(String.init)
        guard words.count <= 3, let first = words.first,
              let last = words.last else { return false }
        return stopWords.contains(first) || stopWords.contains(last)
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
            state = .failed("افتح إعدادات التحكم وأدخل الرابط والتوكن أولاً")
            return
        }
        sessionID = UUID().uuidString
        state = .warming
        let id = sessionID
        workTask?.cancel()
        workTask = Task {
            do {
                _ = try await client.warmup(sessionID: id, source: source)
                if !Task.isCancelled, state == .warming { state = .idle }
            } catch {
                if !Task.isCancelled {
                    state = .failed(Self.friendly(error))
                }
            }
        }
    }

    func send(command raw: String, source: String = "tab") {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        lastCommand = command
        state = .sending
        let id = sessionID
        workTask?.cancel()
        workTask = Task {
            do {
                let response = try await client.command(
                    sessionID: id, source: source, text: command,
                    onRetry: { [weak self] _ in
                        Task { @MainActor in
                            if self?.state == .sending {
                                self?.state = .retrying
                            }
                        }
                    })
                guard !Task.isCancelled else { return }
                await handle(response, command: command)
            } catch {
                guard !Task.isCancelled else { return }
                record(command: command, outcome: Self.friendly(error),
                       succeeded: false)
                state = .failed(Self.friendly(error))
            }
        }
    }

    private func answerConfirmation(_ confirmation: ControlConfirmation,
                                    approved: Bool) {
        state = .sending
        let id = sessionID
        let command = lastCommand
        workTask = Task {
            do {
                let response = try await client.confirm(
                    sessionID: id, confirmationID: confirmation.id,
                    approved: approved)
                guard !Task.isCancelled else { return }
                if approved {
                    await handle(response, command: command)
                } else {
                    let line = "توقف: إجراء لم تطلبه"
                    record(command: command, outcome: line, succeeded: false)
                    state = .done(line)
                }
            } catch {
                guard !Task.isCancelled else { return }
                record(command: command, outcome: Self.friendly(error),
                       succeeded: false)
                state = .failed(Self.friendly(error))
            }
        }
    }

    /// Continuous session: warmup once, then listen -> execute ->
    /// listen until a stop word or 30s of silence. Commands chain
    /// serially while recognition keeps running; each is acked with
    /// a haptic (heard / done / failed) + the Arabic result line.
    func startContinuous(speech: ControlSpeech) {
        guard !continuousActive else { return }
        guard ControlKeychain.isConfigured else {
            state = .failed("افتح إعدادات التحكم وأدخل الرابط والتوكن أولاً")
            return
        }
        continuousActive = true
        continuousGeneration += 1
        let generation = continuousGeneration
        warmup(source: "continuous")
        speech.onActivity = { [weak self, weak speech] in
            guard let self, let speech else { return }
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
                let succeeded = await self.sendAndWait(
                    command: clean, source: "continuous")
                UINotificationFeedbackGenerator().notificationOccurred(
                    succeeded ? .success : .error)
                // 30s of silence is measured from the end of
                // execution too: a long command must not eat the
                // whole window and stop the loop mid-conversation.
                if self.continuousActive {
                    self.armSilenceWatchdog(speech: speech)
                }
            }
        }
        armSilenceWatchdog(speech: speech)
        Task { @MainActor in
            await speech.startContinuous()
            if continuousActive, !speech.isListening {
                // Permission/recognizer failure: never leave a
                // phantom "active" loop that hears nothing.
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
        speech.onUtterance = nil
        speech.onActivity = nil
        speech.stopContinuous()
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
        let command = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return false }
        lastCommand = command
        state = .sending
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
            await handle(response, command: command)
            return true
        } catch {
            if error is CancellationError { return false }
            record(command: command, outcome: Self.friendly(error),
                   succeeded: false)
            state = .failed(Self.friendly(error))
            return false
        }
    }

    /// Stop button: cancels local work. A command already executing
    /// server-side is not recalled — the server's own stop/kill
    /// switch owns that; we say so in the UI copy behind شرح.
    func stop() {
        workTask?.cancel()
        workTask = nil
        state = .idle
    }

    func clearHistory() {
        history = []
        ControlHistoryStore.clear()
    }

    // MARK: - Internals

    private func handle(_ response: ControlAPIClient.Response,
                        command: String) async {
        if let confirmation = response.controlConfirmation {
            // He named it: it runs. He didn't: it stops, one plain
            // status line, no sheet and no lecture.
            answerConfirmation(confirmation,
                               approved: confirmation
                                   .matchesExplicitCommand(command))
            return
        }
        let message = response.displayLine
        record(command: command, outcome: message, succeeded: true)
        state = .done(message)
    }

    private func record(command: String, outcome: String, succeeded: Bool) {
        history.insert(ControlHistoryEntry(
            id: UUID(), date: Date(), command: command,
            outcome: outcome, succeeded: succeeded), at: 0)
        ControlHistoryStore.save(history)
        history = ControlHistoryStore.load()
    }

    private static func friendly(_ error: Error) -> String {
        if error is CancellationError { return "توقف" }
        // Only our own Arabic lines reach the UI; a raw system or
        // server string (English, codes) never does.
        return (error as? ControlAPIClient.APIError)?.errorDescription
            ?? "تعذّر التنفيذ، جرّب مرة ثانية"
    }
}

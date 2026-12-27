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
    static let stopWords: Set<String> = [
        "كافي", "خلص", "انتهى", "بس كافي", "وقف الاستماع", "إيقاف الاستماع"]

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
                    sessionID: id, source: source, text: command)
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
    /// listen until a stop word or 30s of silence. Each command
    /// acked with a haptic + the Arabic result line.
    func startContinuous(speech: ControlSpeech) {
        guard !continuousActive else { return }
        continuousActive = true
        warmup(source: "continuous")
        speech.onUtterance = { [weak self, weak speech] text in
            guard let self, let speech else { return }
            let clean = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if Self.stopWords.contains(clean) {
                self.stopContinuous(speech: speech)
                self.state = .done("تمام، وقفت الاستماع")
                return
            }
            self.armSilenceWatchdog(speech: speech)
            let previous = self.commandChain
            self.commandChain = Task { @MainActor in
                await previous?.value
                await self.sendAndWait(command: clean,
                                       source: "continuous")
                UINotificationFeedbackGenerator()
                    .notificationOccurred(.success)
            }
        }
        armSilenceWatchdog(speech: speech)
        Task { await speech.startContinuous() }
    }

    func stopContinuous(speech: ControlSpeech) {
        continuousActive = false
        silenceWatchdog?.cancel()
        speech.onUtterance = nil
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

    func sendAndWait(command raw: String, source: String) async {
        let command = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        lastCommand = command
        state = .sending
        do {
            let response = try await client.command(
                sessionID: sessionID, source: source, text: command)
            await handle(response, command: command)
        } catch {
            record(command: command, outcome: Self.friendly(error),
                   succeeded: false)
            state = .failed(Self.friendly(error))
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
        (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
    }
}

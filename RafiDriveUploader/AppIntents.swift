import AppIntents
import Foundation

/// Upload a file from Shortcuts / Siri / Spotlight.
/// The file is copied into the shared inbox and handed to the same
/// background engine, so the intent returns immediately.
struct UploadFileIntent: AppIntent {
    static var title: LocalizedStringResource = "رفع إلى RafiDrive"
    static var description = IntentDescription("يرفع ملفاً إلى خادم RafiDrive بالخلفية.")
    // iOS 26+ execution mode; openAppWhenRun (deprecated in 26) stays for
    // iOS 17-25, where supportedModes does not exist. Both must agree.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool = false

    @Parameter(title: "الملف")
    var file: IntentFile

    @Parameter(title: "المجلد", default: "")
    var folder: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard KeychainStore.isConfigured else {
            return .result(dialog: "افتح RafiDrive وأدخل الرابط والتوكن أولاً")
        }
        let destinationFolder = folder.isEmpty ? KeychainStore.folder : folder
        let item: UploadItem
        if let fileURL = file.fileURL {
            // Preferred path: stream-copy from disk, no memory spike.
            item = try QueueStore.importFile(from: fileURL, folder: destinationFolder,
                                             suggestedName: file.filename)
        } else {
            // Fallback for providers that only hand over in-memory data.
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(FileNameSafety.sanitizedDownloadName(file.filename))
            try FileManager.default.createDirectory(
                at: tempURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try await Task.detached {
                try file.data.write(to: tempURL, options: .atomic)
            }.value
            item = try QueueStore.importFile(from: tempURL, folder: destinationFolder,
                                             suggestedName: file.filename)
            try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent())
        }
        UploadEngine.shared.enqueue([item])
        return .result(dialog: "بدأ رفع \(item.name)")
    }
}

struct OpenQueueIntent: AppIntent {
    static var title: LocalizedStringResource = "فتح قائمة الرفع"
    static var description = IntentDescription("يفتح RafiDrive على قائمة الرفع.")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        .result()
    }
}

struct RafiDriveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: UploadFileIntent(),
            phrases: [
                "ارفع ملف إلى \(.applicationName)",
                "رفع إلى \(.applicationName)",
            ],
            shortTitle: "رفع ملف",
            systemImageName: "arrow.up.circle.fill")
        AppShortcut(
            intent: OpenQueueIntent(),
            phrases: ["افتح \(.applicationName)"],
            shortTitle: "قائمة الرفع",
            systemImageName: "list.bullet")
        AppShortcut(
            intent: StartControlIntent(),
            phrases: [
                "بدء التحكم في \(.applicationName)",
                "تحكم في \(.applicationName)",
            ],
            shortTitle: "بدء التحكم",
            systemImageName: "mic.fill")
    }
}


/// Start a control session. This is the action AssistiveTouch
/// long-press and the Siri phrase run: warmup fires immediately so
/// reconnect overlaps his speech, then the «تحكم» tab is in front.
struct StartControlIntent: AppIntent {
    static var title: LocalizedStringResource = "بدء التحكم"
    static var description = IntentDescription("يفتح RafiDrive على تبويب التحكم ويجهّز الجلسة.")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ControlSession.shared.requestStart(source: "shortcut")
        return .result()
    }
}

/// Warmup only, in the background — for a Shortcut that then
/// dictates and posts the command itself.
struct WarmupControlIntent: AppIntent {
    static var title: LocalizedStringResource = "تجهيز التحكم"
    static var description = IntentDescription("يجهّز جلسة التحكم بالخلفية.")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard ControlKeychain.isConfigured else {
            return .result(dialog: "افتح RafiDrive وأدخل رابط التحكم ورمز الاقتران أولاً")
        }
        let client = ControlAPIClient()
        do {
            _ = try await client.warmup(sessionID: UUID().uuidString,
                                        source: "shortcut")
            return .result(dialog: "جاهز")
        } catch {
            return .result(dialog: "\(ControlSession.friendly(error))")
        }
    }
}

/// Send one dictated/typed command from Shortcuts or Siri. His
/// explicit command runs directly; an action not in his command
/// stops and is reported in one plain line.
struct SendControlCommandIntent: AppIntent {
    static var title: LocalizedStringResource = "تنفيذ أمر تحكم"
    static var description = IntentDescription("يرسل أمراً صوتياً أو مكتوباً للتنفيذ.")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool = false

    @Parameter(title: "الأمر")
    var command: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if AutoBackupStore.biometricLock {
            let unlocked = await BiometricGate.authenticate(reason: "تنفيذ أمر تحكم")
            guard unlocked else {
                return .result(dialog: "التطبيق مقفول")
            }
        }
        guard ControlKeychain.isConfigured else {
            return .result(dialog: "افتح RafiDrive وأدخل رابط التحكم ورمز الاقتران أولاً")
        }
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .result(dialog: "ماكو أمر للتنفيذ")
        }
        let client = ControlAPIClient()
        let sessionID = UUID().uuidString
        async let warm: Void = {
            _ = try? await client.warmup(sessionID: sessionID, source: "siri")
        }()
        try? await Task.sleep(nanoseconds: 200_000_000)
        _ = await warm
        do {
            var response = try await client.command(
                sessionID: sessionID, source: "siri", text: text)
            var depth = 0
            var answered: Set<String> = []
            while let confirmation = response.controlConfirmation, depth < 3 {
                depth += 1
                if answered.contains(confirmation.id) { break }
                answered.insert(confirmation.id)
                let approved = confirmation.matchesExplicitCommand(text)
                response = try await client.confirm(
                    sessionID: sessionID, confirmationID: confirmation.id,
                    approved: approved)
                if !approved {
                    return .result(dialog: "توقف: إجراء لم تطلبه")
                }
            }
            if response.controlConfirmation != nil {
                return .result(dialog: "توقف: إجراء لم تطلبه")
            }
            return .result(dialog: "\(response.displayLine)")
        } catch {
            return .result(dialog: "\(ControlSession.friendly(error))")
        }
    }
}

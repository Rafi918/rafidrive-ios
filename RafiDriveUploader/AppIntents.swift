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
                .appendingPathComponent(file.filename)
            try file.data.write(to: tempURL, options: .atomic)
            item = try QueueStore.importFile(from: tempURL, folder: destinationFolder,
                                             suggestedName: file.filename)
            try? FileManager.default.removeItem(at: tempURL)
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
    }
}

import BackgroundTasks
import Foundation
import SwiftUI
import UserNotifications

@main
struct RafiDriveUploaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = UploadEngine.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var locked = AutoBackupStore.biometricLock
    @State private var obscured = false
    @StateObject private var control = ControlSession.shared
    @State private var selectedTab = 0

    var body: some Scene {
        WindowGroup {
            Group {
                if locked {
                    LockView {
                        locked = false
                        ControlSession.shared.appLocked = false
                    }
                } else {
                    TabView(selection: $selectedTab) {
                        ContentView().tag(0)
                            .tabItem {
                                Label("الرفع", systemImage: "arrow.up.circle.fill")
                            }
                        DownloadView().tag(1)
                            .tabItem {
                                Label("تنزيل", systemImage: "arrow.down.circle.fill")
                            }
                        GalleryView().tag(2)
                            .tabItem {
                                Label("المعرض", systemImage: "photo.on.rectangle.angled")
                            }
                        MapView().tag(3)
                            .tabItem {
                                Label("الخريطة", systemImage: "map.fill")
                            }
                        TrashView().tag(4)
                            .tabItem {
                                Label("المهملات", systemImage: "trash.fill")
                            }
                        ControlView().tag(5)
                            .tabItem {
                                Label("تحكم", systemImage: "mic.fill")
                            }
                    }
                }
            }
                .environmentObject(engine)
                // Arabic-first UI, right-to-left everywhere.
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "ar"))
                .tint(Color.rafiViolet)
                .overlay {
                    if obscured {
                        Color.black.ignoresSafeArea()
                    }
                }
                .onOpenURL { url in
                    if url.scheme == "rafidrive", url.host == "control" {
                        Task { @MainActor in
                            ControlSession.shared.requestStart(source: "url")
                        }
                    }
                }
                .onChange(of: control.startRequested) { _, requested in
                    if requested { selectedTab = 5 }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        engine.resumeQueue()
                        DownloadEngine.shared.drainSharedURLs()
                        Task { await engine.refreshConnection() }
                    } else if phase == .inactive {
                        if AutoBackupStore.biometricLock { obscured = true }
                    } else if phase == .background {
                        DownloadEngine.shared.handleEnterBackground()
                        AppDelegate.scheduleRefresh()
                        if AutoBackupStore.biometricLock {
                            locked = true
                            obscured = true
                            ControlSession.shared.appLocked = true
                            ControlSession.shared.lockInterrupted()
                        }
                    }
                    if phase == .active {
                        obscured = false
                        if !locked { ControlSession.shared.appLocked = false }
                    }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        ControlFollowUpNotifier.register()
        // Touch the engines early so the background session delegates
        // are registered before iOS delivers pending completion events.
        _ = UploadEngine.shared
        _ = DownloadEngine.shared
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: SharedConstants.refreshTaskID, using: nil) { task in
            // setTaskCompleted must be called exactly once: the
            // expiration handler and the work task race, and the
            // loser must not complete it a second time.
            let completion = BGCompletion(task: task)
            let work = Task { @MainActor in
                UploadEngine.shared.resumeQueue()
                await BackupManager.shared.scanIfEnabled()
                completion.finish(success: !Task.isCancelled)
            }
            task.expirationHandler = {
                work.cancel()
                completion.finish(success: false)
            }
            Self.scheduleRefresh()
        }
        return true
    }

    /// iOS relaunches the app in the background when background transfers
    /// finish; the completion handler must be called once events are drained
    /// (UploadEngine does that in urlSessionDidFinishEvents).
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        switch identifier {
        case SharedConstants.backgroundSessionID,
             SharedConstants.backgroundSessionID + ".share":
            UploadEngine.shared.backgroundCompletionHandler = completionHandler
        case DownloadEngine.sessionID:
            DownloadEngine.shared.backgroundCompletionHandler = completionHandler
        default:
            completionHandler()
        }
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: SharedConstants.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Not silent: without this, auto-backup simply never runs
            // in the background and nobody knows why.
            print("BGAppRefresh submit failed: \(error)")
        }
    }

    // Show completion notifications even while the app is in the foreground.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        guard response.notification.request.content.categoryIdentifier
                == ControlFollowUpNotifier.categoryID else { return }
        if response.actionIdentifier == ControlFollowUpNotifier.cancelAction {
            await MainActor.run { ControlSession.shared.stop() }
            return
        }
        let text: String
        if let typed = response as? UNTextInputNotificationResponse {
            text = typed.userText
        } else {
            return
        }
        await MainActor.run {
            ControlSession.shared.handleNotificationFollowUp(text)
        }
    }
}


/// Exactly-once BGTask completion (expiration vs work race).
private final class BGCompletion: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var done = false
    init(task: BGTask) { self.task = task }
    func finish(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        task.setTaskCompleted(success: success)
    }
}

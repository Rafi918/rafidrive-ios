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

    var body: some Scene {
        WindowGroup {
            Group {
                if locked {
                    LockView { locked = false }
                } else {
                    TabView {
                        ContentView()
                            .tabItem {
                                Label("الرفع", systemImage: "arrow.up.circle.fill")
                            }
                        DownloadView()
                            .tabItem {
                                Label("تنزيل", systemImage: "arrow.down.circle.fill")
                            }
                        GalleryView()
                            .tabItem {
                                Label("المعرض", systemImage: "photo.on.rectangle.angled")
                            }
                        MapView()
                            .tabItem {
                                Label("الخريطة", systemImage: "map.fill")
                            }
                        TrashView()
                            .tabItem {
                                Label("المهملات", systemImage: "trash.fill")
                            }
                    }
                }
            }
                .environmentObject(engine)
                // Arabic-first UI, right-to-left everywhere.
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "ar"))
                .tint(Color.rafiViolet)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        engine.resumeQueue()
                        DownloadEngine.shared.drainSharedURLs()
                        Task { await engine.refreshConnection() }
                    } else if phase == .background {
                        DownloadEngine.shared.handleEnterBackground()
                        AppDelegate.scheduleRefresh()
                        if AutoBackupStore.biometricLock { locked = true }
                    }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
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
        case SharedConstants.backgroundSessionID:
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

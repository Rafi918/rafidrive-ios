import BackgroundTasks
import SwiftUI
import UserNotifications

@main
struct RafiDriveUploaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = UploadEngine.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                // Arabic-first UI, right-to-left everywhere.
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "ar"))
                .tint(Color("AccentColor"))
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        engine.resumeQueue()
                        Task { await engine.refreshConnection() }
                    } else if phase == .background {
                        AppDelegate.scheduleRefresh()
                    }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Touch the engine early so the background session delegate is
        // registered before iOS delivers pending completion events.
        _ = UploadEngine.shared
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: SharedConstants.refreshTaskID, using: nil) { task in
            task.expirationHandler = {
                task.setTaskCompleted(success: false)
            }
            Task { @MainActor in
                UploadEngine.shared.resumeQueue()
                await BackupManager.shared.scanIfEnabled()
                task.setTaskCompleted(success: true)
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
        guard identifier == SharedConstants.backgroundSessionID else {
            completionHandler()
            return
        }
        UploadEngine.shared.backgroundCompletionHandler = completionHandler
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: SharedConstants.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // Show completion notifications even while the app is in the foreground.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

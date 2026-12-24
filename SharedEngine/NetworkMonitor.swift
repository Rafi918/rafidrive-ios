import Foundation
import Network

/// Tracks whether the current path is Wi-Fi, for the auto-backup
/// "Wi-Fi only" gate (Google Photos / iCloud Photos pattern).
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "me.devrafi.rafidrive.network-monitor")
    private(set) var isOnWiFi = false
    private(set) var isOnline = false
    /// Called (on the monitor queue) whenever connectivity changes.
    var onChange: (() -> Void)?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.isOnWiFi = path.usesInterfaceType(.wifi)
            self.isOnline = path.status == .satisfied
            self.onChange?()
        }
        monitor.start(queue: queue)
    }
}

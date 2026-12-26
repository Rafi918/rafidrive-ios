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
    /// False until the first path is known: isOnWiFi=false before that
    /// means "unknown", not "no Wi-Fi", and the UI must say so.
    private(set) var hasReceivedPath = false
    /// Called (on the monitor queue) whenever connectivity changes.
    var onChange: (() -> Void)?
    /// Additional observers (download engine wakes on reconnect).
    /// NWPathMonitor callbacks only — no polling, no idle CPU.
    private var observers: [(Bool) -> Void] = []
    private let observersLock = NSLock()

    func addObserver(_ observer: @escaping (Bool) -> Void) {
        observersLock.lock(); observers.append(observer); observersLock.unlock()
    }

    private func notifyObservers() {
        observersLock.lock(); let current = observers; observersLock.unlock()
        for observer in current { observer(isOnline) }
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.isOnWiFi = path.usesInterfaceType(.wifi)
            self.isOnline = path.status == .satisfied
            self.hasReceivedPath = true
            self.onChange?()
            self.notifyObservers()
        }
        monitor.start(queue: queue)
    }

    /// Re-read the current path and notify. The first pathUpdate can
    /// fire before the engine assigns onChange; without this re-sync
    /// the Wi-Fi gate could miss that Wi-Fi is already up and hold
    /// auto-backup items queued until the next network change.
    func syncCurrentPath() {
        let path = monitor.currentPath
        isOnWiFi = path.usesInterfaceType(.wifi)
        isOnline = path.status == .satisfied
        hasReceivedPath = true
        onChange?()
        notifyObservers()
    }
}

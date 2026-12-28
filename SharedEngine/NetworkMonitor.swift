import Foundation
import Network

/// Tracks whether the current path is Wi-Fi, for the auto-backup
/// "Wi-Fi only" gate (Google Photos / iCloud Photos pattern).
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "me.devrafi.rafidrive.network-monitor")
    private let stateLock = NSLock()
    private var _isOnWiFi = false
    private var _isOnline = false
    private var _hasReceivedPath = false
    var isOnWiFi: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isOnWiFi
    }
    var isOnline: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isOnline
    }
    /// False until the first path is known: isOnWiFi=false before that
    /// means "unknown", not "no Wi-Fi", and the UI must say so.
    var hasReceivedPath: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _hasReceivedPath
    }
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
            self.stateLock.lock()
            self._isOnWiFi = path.usesInterfaceType(.wifi)
            self._isOnline = path.status == .satisfied
            self._hasReceivedPath = true
            self.stateLock.unlock()
            APIClient.invalidateResolvedBase()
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
        stateLock.lock()
        _isOnWiFi = path.usesInterfaceType(.wifi)
        _isOnline = path.status == .satisfied
        _hasReceivedPath = true
        stateLock.unlock()
        onChange?()
        notifyObservers()
    }
}

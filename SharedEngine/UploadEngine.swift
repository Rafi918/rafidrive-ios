import ActivityKit
import Combine
import Foundation
import UserNotifications
import WidgetKit
#if !APP_EXTENSION
import UIKit
#endif

/// Background upload engine, shared by the app and the Share Extension.
///
/// - Every ready file starts immediately; a chunked file keeps up to
///   8 chunk uploads in flight. Extra tasks wait in the daemon.
/// - All data transfer runs on a background URLSession, so uploads continue
///   after leaving the app and survive process death (taskDescription
///   carries the queue metadata needed to re-attach on relaunch).
/// - Files <= 32 MiB use the one-shot endpoint directly from the
///   inbox file. Larger files are sliced into temp chunk files, because
///   background upload tasks must read from a file, not from memory.
///   Each slice starts uploading the moment it lands — slicing no
///   longer waits for a whole parallel batch before the first byte.
@MainActor
final class UploadEngine: NSObject, ObservableObject {
    static let shared = UploadEngine()

    @Published private(set) var items: [UploadItem] = []
    @Published private(set) var connection: ConnectionKind = .unknown
    /// Last import failure, shown to the user instead of failing silently.
    @Published var lastImportError: String?
    /// Live upload speed per item (bytes/sec, smoothed) for speed + ETA.
    @Published private(set) var speeds: [UUID: Double] = [:]
    /// Vault usage from /api/app/stats; nil until the server answers.
    @Published private(set) var serverStats: APIClient.ServerStats?
    /// Bumps on every completion so the UI can haptic/animate.
    @Published private(set) var completionTick = 0
    private var speedSamples: [UUID: (bytes: Int64, date: Date)] = [:]

    /// Set by the app delegate in handleEventsForBackgroundURLSession.
    var backgroundCompletionHandler: (() -> Void)?

    private var session: URLSession!
    private var activeItemIDs: Set<UUID> = []
    private var inflight: [Int: TaskMeta] = [:]          // taskIdentifier -> meta
    private var inflightSent: [Int: Int64] = [:]         // taskIdentifier -> bytes
    private var responseData: [Int: Data] = [:]
    private var pendingChunkOffsets: [UUID: [Int64]] = [:]
    private var retryAfter: [UUID: Date] = [:]
    private var baseCache: (base: String, kind: ConnectionKind, date: Date)?
    #if !APP_EXTENSION
    private var liveActivity: Activity<UploadActivityAttributes>?
    #endif
    private var lastActivityUpdate = Date.distantPast
    private var lastWidgetUpdate = Date.distantPast
    private var finishedThisSession = 0
    private var finishedAutoThisSession = 0
    private var lastChunkStartedAt = Date.distantPast
    /// Bumped on pause/remove/fail so an in-flight off-main slicing
    /// loop knows its results are stale and must not create tasks.
    private var scheduleGeneration: [UUID: Int] = [:]
    /// Items whose chunk-slicing loop is currently running.
    private var slicingInFlight: Set<UUID> = []
    /// Schedule request that arrived while a slicing loop owned the
    /// item (e.g. pause→resume mid-slice): replayed when the loop
    /// exits so the request is never silently dropped.
    private var deferredSchedule: [UUID: (base: String, token: String)] = [:]
    /// Throttles progress publishing from didSendBodyData (see there).
    private var lastProgressPublish = Date.distantPast
    private var persistSoonTask: Task<Void, Never>?
    /// In-flight server verification polls, so the watchdog cannot
    /// stack a second exists/files request for the same item.
    private var verifyingInFlight: Set<UUID> = []
    /// Why a queued item is not moving yet, short Arabic for its row.
    /// Recomputed on every processQueue + watchdog tick. A queued row
    /// must never show a bare «بالانتظار» with no reason: the gates
    /// below (Wi-Fi/charging/night/travel, retry backoff) used to hold
    /// items invisibly, which reads exactly like a hang.
    @Published private(set) var waitReasons: [UUID: String] = [:]
    /// Items the user explicitly said «ارفع الآن» for: auto-backup
    /// gates do not hold these back (retries of the same attempt too).
    private var gateOverrides: Set<UUID> = []
    /// Last sign of life per uploading item (start, bytes sent, chunk
    /// ack). The watchdog uses it to spot a pre-transfer hang — an
    /// item stuck in hashing/ping/exists/init with no background task
    /// yet — without ever touching a live background task.
    private var lastProgressAt: [UUID: Date] = [:]
    private var wakeTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    #if !APP_EXTENSION
    private var batteryObserver: NSObjectProtocol?
    #endif

    static var isCharging: Bool {
        #if !APP_EXTENSION
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
        #else
        return true   // extension cannot read battery; app gate decides
        #endif
    }

    private override init() {
        super.init()
        let config = URLSessionConfiguration.background(
            withIdentifier: SharedConstants.backgroundSessionID)
        config.isDiscretionary = false            // start now, don't wait for "ideal" conditions
        config.sessionSendsLaunchEvents = true    // relaunch app to deliver completion events
        // Only claim the shared container when the entitlement is really
        // there; a stripped App Group must not break the session.
        if SharedConstants.hasAppGroup {
            config.sharedContainerIdentifier = SharedConstants.appGroupID
        }
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        // Low Data Mode must not throttle a user-started upload.
        config.allowsConstrainedNetworkAccess = true
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = SharedConstants.maxParallelChunks
        config.networkServiceType = .responsiveData
        // Hand over between Wi-Fi and cellular instead of failing the
        // chunk and re-sending from zero. (Handover needs no
        // special entitlement; aggregate would.)
        config.multipathServiceType = .handover
        // Idle timeout, not total: a stalled connection gets 2 minutes
        // to recover before the chunk restarts (default 60s restarted
        // chunks on flaky links that would have recovered).
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        items = QueueStore.load()
        // When Wi-Fi appears, gated auto-backup items can start.
        NetworkMonitor.shared.onChange = { [weak self] in
            Task { @MainActor in self?.processQueue() }
        }
        // The first path update may already have fired before onChange
        // was assigned; re-sync so the Wi-Fi gate sees reality now.
        NetworkMonitor.shared.syncCurrentPath()
        #if !APP_EXTENSION
        // Charging gate: plugging in must start gated items. Nothing
        // observed battery state before, so «شحن فقط» items waited
        // until an unrelated foreground/network event.
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.processQueue() }
        }
        #endif
        startWatchdog()
        resumeQueue()
        // A previous process may have left the lock-screen Live
        // Activity up after the queue went idle (background relaunch
        // never re-adopted `liveActivity`, so end() was a no-op).
        reconcileLiveActivity()
    }

    // MARK: - Derived state

    var totalProgress: Double {
        let relevant = items.filter { $0.state != .failed }
        let total = relevant.reduce(Int64(0)) { $0 + $1.size }
        guard total > 0 else { return 0 }
        let sent = relevant.reduce(Int64(0)) { $0 + min($1.bytesSent, $1.size) }
        return Double(sent) / Double(total)
    }

    var doneCount: Int { items.filter { $0.state == .done }.count }
    var hasActiveWork: Bool {
        items.contains { $0.state == .queued || $0.state == .uploading }
    }

    // MARK: - Public API

    /// Copy files into the shared inbox (off the main thread) and enqueue.
    /// Imports run 4-wide: copying a bulk pick one file at a time left
    /// the flash idle between files. Order is preserved.
    func addFiles(urls: [URL], folder: String) async {
        var slots: [UploadItem?] = Array(repeating: nil, count: urls.count)
        var failureSlots: [String?] = Array(repeating: nil, count: urls.count)
        var index = 0
        while index < urls.count {
            let batch = Array(urls[index..<min(index + 4, urls.count)])
            let jobs = batch.map { url in
                Task.detached(priority: .userInitiated) {
                    try QueueStore.importFile(from: url, folder: folder)
                }
            }
            for (offset, job) in jobs.enumerated() {
                do {
                    slots[index + offset] = try await job.value
                } catch {
                    failureSlots[index + offset] =
                        "\(batch[offset].lastPathComponent): \(APIClient.friendly(error))"
                }
            }
            index += batch.count
        }
        let imported = slots.compactMap { $0 }
        let failures = failureSlots.compactMap { $0 }
        if !failures.isEmpty {
            lastImportError = "تعذّر إضافة \(failures.count) ملف:\n"
                + failures.joined(separator: "\n")
        }
        enqueue(imported)
    }

    func enqueue(_ newItems: [UploadItem]) {
        guard !newItems.isEmpty else { return }
        // Re-read the persisted queue first: the Share Extension may have
        // appended items while this process was suspended.
        mergePersistedQueue()
        items.append(contentsOf: newItems)
        persist()
        requestNotificationPermission()
        processQueue()
    }

    func pause(_ id: UUID) {
        scheduleGeneration[id, default: 0] += 1
        pendingChunkOffsets[id] = nil
        cancelTasks(for: id)
        updateItem(id) { $0.state = .paused; $0.errorMessage = nil }
        activeItemIDs.remove(id)
        gateOverrides.remove(id)
        lastProgressAt[id] = nil
        clearSpeed(id)
        persist()
        processQueue()
    }

    func resume(_ id: UUID) {
        retryAfter[id] = nil
        // An explicit resume means "now": auto-backup gates must not
        // silently re-hold the item the user just restarted.
        gateOverrides.insert(id)
        updateItem(id) {
            $0.state = .queued
            $0.retryCount = 0
            $0.errorMessage = nil
            $0.awaitingVerification = nil
        }
        persist()
        processQueue()
    }

    /// Explicit «ارفع الآن» for a queued item held by an auto-backup
    /// gate or a retry backoff: bypass both and start immediately.
    func uploadNow(_ id: UUID) {
        gateOverrides.insert(id)
        retryAfter[id] = nil
        if items.first(where: { $0.id == id })?.state == .queued {
            // A stale active flag with no live attempt would exclude
            // the item from processQueue forever; the user pressing
            // play is proof nothing is actually moving.
            activeItemIDs.remove(id)
            updateItem(id) { $0.errorMessage = nil }
        }
        persist()
        processQueue()
    }

    func remove(_ id: UUID) {
        scheduleGeneration[id, default: 0] += 1
        pendingChunkOffsets[id] = nil
        cancelTasks(for: id)
        if let item = items.first(where: { $0.id == id }) {
            deleteLocalFiles(for: item)
        }
        items.removeAll { $0.id == id }
        activeItemIDs.remove(id)
        gateOverrides.remove(id)
        lastProgressAt[id] = nil
        retryAfter[id] = nil
        persist()
        updateWidgetSnapshot(force: true)
        processQueue()
    }

    /// Quick edit before upload: rotate 90° or center-crop square.
    /// Rewrites the inbox file as JPEG and resets hash/upload state so
    /// dedup and chunking start clean. Only for not-yet-uploading items.
    func editImage(_ id: UUID, rotate: Bool) {
        #if !APP_EXTENSION
        guard let item = items.first(where: { $0.id == id }),
              item.state == .queued || item.state == .paused
                || item.state == .failed,
              let url = item.localURL,
              let image = UIImage(contentsOfFile: url.path) else { return }
        let edited: UIImage?
        if rotate {
            let size = CGSize(width: image.size.height, height: image.size.width)
            edited = UIGraphicsImageRenderer(size: size).image { context in
                context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
                context.cgContext.rotate(by: .pi / 2)
                image.draw(in: CGRect(x: -image.size.width / 2,
                                      y: -image.size.height / 2,
                                      width: image.size.width,
                                      height: image.size.height))
            }
        } else {
            let side = min(image.size.width, image.size.height)
            let rect = CGRect(x: (image.size.width - side) / 2,
                              y: (image.size.height - side) / 2,
                              width: side, height: side)
            edited = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
                .image { _ in
                    image.draw(at: CGPoint(x: -rect.minX, y: -rect.minY))
                }
        }
        guard let edited, let data = edited.jpegData(compressionQuality: 0.92)
        else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            lastImportError = APIClient.friendly(error)
            return
        }
        updateItem(id) {
            $0.size = Int64(data.count)
            $0.bytesSent = 0
            $0.contentHash = nil
            $0.uploadID = nil
            $0.completedOffsets = []
            if !$0.name.lowercased().hasSuffix(".jpg") {
                $0.name = ($0.name as NSString).deletingPathExtension + ".jpg"
            }
        }
        persist()
        #endif
    }

    func pauseAll() {
        for item in items where item.state == .queued || item.state == .uploading {
            pause(item.id)
        }
    }

    func resumeAll() {
        for item in items where item.state == .paused || item.state == .failed {
            resume(item.id)
        }
        // ▶ must also move queued items held by a gate/backoff —
        // before, it did nothing for exactly the stuck-looking rows,
        // so the obvious remedy on screen was a dead button.
        for item in items where item.state == .queued {
            uploadNow(item.id)
        }
    }

    func clearDone() {
        items.removeAll { $0.state == .done || $0.state == .duplicate }
        finishedThisSession = 0
        finishedAutoThisSession = 0
        persist()
        updateWidgetSnapshot(force: true)
        refreshWaitReasons()
        reconcileLiveActivity()
    }

    /// Called on launch, on foreground, and from the BGAppRefreshTask.
    func resumeQueue() {
        // Retry timers die with the process. A future retryAfter is
        // kept (the backoff is still owed), but processQueue below
        // re-arms the wake-up for it — before, nothing did, so an item
        // relaunched inside its backoff stayed queued forever while
        // the app remained open.
        retryAfter = retryAfter.filter { $0.value > Date() }
        mergePersistedQueue()
        // Re-attach to background tasks first (they may have been created
        // by the Share Extension, or survived this process's death), then
        // requeue anything marked uploading that has no live task.
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else { return }
                for task in tasks {
                    guard let meta = TaskMeta.decode(task.taskDescription) else { continue }
                    self.inflight[task.taskIdentifier] = meta
                    self.activeItemIDs.insert(meta.itemID)
                    self.lastProgressAt[meta.itemID] = Date()
                    self.updateItem(meta.itemID) { $0.state = .uploading }
                }
                let liveItemIDs = Set(self.inflight.values.map { $0.itemID })
                var verifyIDs: [UUID] = []
                for index in self.items.indices
                where self.items[index].state == .uploading
                    && !liveItemIDs.contains(self.items[index].id)
                    && !self.activeItemIDs.contains(self.items[index].id) {
                    if self.items[index].awaitingVerification == true {
                        // Transfer already finished; resume verification
                        // instead of re-uploading and deleting nothing.
                        self.activeItemIDs.insert(self.items[index].id)
                        verifyIDs.append(self.items[index].id)
                    } else {
                        self.items[index].state = .queued
                    }
                }
                self.persist()
                self.reconcileLiveActivity()
                for id in verifyIDs {
                    Task { await self.verifyStored(id) }
                }
                self.processQueue()
            }
        }
    }

    func refreshConnection() async {
        guard KeychainStore.isConfigured else { connection = .unknown; return }
        if let resolved = try? await resolveBase() {
            connection = resolved.kind
            if let token = KeychainStore.appToken {
                if let stats = await APIClient.appStats(base: resolved.base, token: token) {
                    serverStats = stats
                }
            }
        }
    }

    var failedCount: Int { items.filter { $0.state == .failed }.count }

    /// Manual retry for everything that failed (Nextcloud pattern).
    func retryFailed() {
        for item in items where item.state == .failed { resume(item.id) }
    }

    /// Seconds left for an item at its current smoothed speed.
    func eta(for item: UploadItem) -> TimeInterval? {
        guard item.state == .uploading,
              let speed = speeds[item.id], speed > 1024 else { return nil }
        return Double(max(0, item.size - item.bytesSent)) / speed
    }

    var totalSpeed: Double { speeds.values.reduce(0, +) }

    /// EMA speed from bytesSent deltas; resets when an item stalls/restarts.
    private func sampleSpeed(itemID: UUID) {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        let now = Date()
        guard let last = speedSamples[itemID] else {
            speedSamples[itemID] = (item.bytesSent, now)
            return
        }
        let dt = now.timeIntervalSince(last.date)
        guard dt >= 0.4 else { return }  // keep the older anchor
        speedSamples[itemID] = (item.bytesSent, now)
        let delta = item.bytesSent - last.bytes
        guard delta >= 0 else { speeds[itemID] = nil; return }
        let instant = Double(delta) / dt
        let previous = speeds[itemID] ?? instant
        speeds[itemID] = previous * 0.6 + instant * 0.4
    }

    private func clearSpeed(_ itemID: UUID) {
        speeds[itemID] = nil
        speedSamples[itemID] = nil
    }

    // MARK: - Queue processing

    private func processQueue() {
        // Start every queued item NOW, in parallel. A background
        // URLSession only continues tasks that already exist when the
        // user leaves the app — starting one file at a time meant the
        // rest of the queue waited until the app was reopened.
        // Concurrency on the wire is capped by
        // httpMaximumConnectionsPerHost; extra tasks simply wait in
        // the background daemon, which is exactly what we want.
        let now = Date()
        let gates = currentGates(now: now)
        let ready = items.filter {
            $0.state == .queued
                && !activeItemIDs.contains($0.id)
                && (retryAfter[$0.id] ?? .distantPast) <= now
                && !isGateBlocked($0, gates: gates)
        }
        if ready.isEmpty {
            if !hasActiveWork { endLiveActivity() }
        } else {
            for next in ready {
                activeItemIDs.insert(next.id)
                lastProgressAt[next.id] = now
                updateItem(next.id) { $0.state = .uploading; $0.errorMessage = nil }
            }
            persist()
            startLiveActivityIfNeeded()
            for next in ready {
                Task { await startUpload(itemID: next.id) }
            }
        }
        // Even when nothing started: publish why each queued item is
        // waiting, and arm the wake-up for when it can start on its
        // own (retry expiry / 23:00). Skipping this on the empty path
        // was the hang: gated/backoff items had no reason and no timer.
        refreshWaitReasons(now: now, gates: gates)
        scheduleWakeup(now: now, gates: gates)
    }

    /// Auto-backup gates, evaluated once per queue pass so the filter,
    /// the wait reasons and the wake-up all agree.
    private struct Gates {
        var wifi: Bool
        var charging: Bool
        var night: Bool
        var travel: Bool
        var any: Bool { wifi || charging || night || travel }
    }

    private func currentGates(now: Date) -> Gates {
        let hour = Calendar.current.component(.hour, from: now)
        return Gates(
            wifi: AutoBackupStore.wifiOnly && !NetworkMonitor.shared.isOnWiFi,
            charging: AutoBackupStore.chargingOnly && !Self.isCharging,
            night: AutoBackupStore.nightOnly && !(hour >= 23 || hour < 6),
            travel: AutoBackupStore.travelMode)
    }

    private func isGateBlocked(_ item: UploadItem, gates: Gates) -> Bool {
        gates.any && item.isAutoBackup == true
            && !gateOverrides.contains(item.id)
    }

    /// Short Arabic reason per waiting item, shown on its row. Gate
    /// first (it outlasts a backoff), then the retry countdown.
    private func refreshWaitReasons(now: Date = Date(), gates: Gates? = nil) {
        let gates = gates ?? currentGates(now: now)
        var reasons: [UUID: String] = [:]
        for item in items {
            switch item.state {
            case .queued:
                if isGateBlocked(item, gates: gates) {
                    reasons[item.id] = gateReason(gates)
                } else if let retry = retryAfter[item.id], retry > now {
                    let secs = max(1, Int(retry.timeIntervalSince(now).rounded(.up)))
                    reasons[item.id] = "إعادة محاولة بعد \(secs) ث"
                } else if activeItemIDs.contains(item.id) {
                    reasons[item.id] = "يجهّز…"
                } else {
                    reasons[item.id] = "يبدأ هسه…"
                }
            case .uploading:
                if item.awaitingVerification == true {
                    reasons[item.id] = "يتوثّق على الخادم…"
                } else if item.bytesSent == 0,
                   !inflight.values.contains(where: { $0.itemID == item.id }) {
                    // Hashing/ping/exists/init phase: no background task
                    // exists yet and bytes are still 0 — say so instead
                    // of looking frozen at 0%.
                    reasons[item.id] = "يجهّز الرفع…"
                }
            default:
                break
            }
        }
        if reasons != waitReasons { waitReasons = reasons }
    }

    private func gateReason(_ gates: Gates) -> String {
        if gates.travel { return "موقوف: وضع السفر" }
        if gates.night { return "ينتظر الساعة 11 بالليل" }
        if gates.wifi {
            return NetworkMonitor.shared.hasReceivedPath
                ? "ينتظر Wi-Fi" : "يتحقق من الشبكة…"
        }
        return "ينتظر الشحن"
    }

    /// Arm one wake-up for the earliest moment a queued item becomes
    /// ready on its own: a retry backoff expiring, or the night gate
    /// opening at 23:00. Event gates (Wi-Fi appearing, plugging in,
    /// travel toggle) re-run processQueue themselves, and the
    /// watchdog is the backstop if an event is ever missed.
    private func scheduleWakeup(now: Date, gates: Gates) {
        var candidates: [Date] = []
        for item in items where item.state == .queued {
            if let retry = retryAfter[item.id], retry > now {
                candidates.append(retry)
            }
        }
        if gates.night,
           items.contains(where: {
               $0.state == .queued && isGateBlocked($0, gates: gates)
           }),
           let nightStart = Calendar.current.nextDate(
               after: now,
               matching: DateComponents(hour: 23, minute: 0, second: 5),
               matchingPolicy: .nextTime) {
            candidates.append(nightStart)
        }
        wakeTask?.cancel()
        wakeTask = nil
        guard let next = candidates.min() else { return }
        // Cap the sleep at an hour: processQueue re-arms on every
        // pass, so a long night wait stays honest across suspension
        // and settings changes instead of sleeping through them.
        let delay = min(max(next.timeIntervalSince(now), 0.2), 3600)
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.processQueue()
        }
    }

    /// Backstop so no item can sit forever while this process lives:
    /// every 15s with active work, clear a stale active flag on a
    /// queued item (that combination excludes it from processQueue
    /// permanently and no live attempt owns a queued item), fail over
    /// a pre-transfer hang (uploading 3+ minutes with no background
    /// task, no pending chunks and no slicing — hashing/ping/exists/
    /// init all time out far sooner; the retry re-runs them), then
    /// re-run processQueue so a gate that opened without an event
    /// reaching us still starts work. Live background tasks are
    /// never touched, so background transfer is unaffected; while
    /// the app is suspended this pauses with it and scenePhase /
    /// network monitor / BGAppRefresh cover the return.
    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                // 1s while a retry countdown is on screen so it ticks
                // smoothly; 15s otherwise (pure backstop).
                let countingDown = self?.retryAfter.values
                    .contains { $0 > Date() } ?? false
                try? await Task.sleep(for: .seconds(countingDown ? 1 : 15))
                guard let self else { return }
                guard !Task.isCancelled, self.hasActiveWork else { continue }
                self.watchdogTick()
            }
        }
    }

    private func watchdogTick() {
        let now = Date()
        for item in items {
            if item.state == .queued, activeItemIDs.contains(item.id) {
                activeItemIDs.remove(item.id)
            } else if item.state == .uploading,
                      item.awaitingVerification == true {
                // Transfer finished; keep polling verification. The
                // local inbox copy stays until the vault confirms.
                if !activeItemIDs.contains(item.id) {
                    activeItemIDs.insert(item.id)
                }
                Task { await self.verifyStored(item.id) }
            } else if item.state == .uploading,
                      activeItemIDs.contains(item.id),
                      !slicingInFlight.contains(item.id),
                      (pendingChunkOffsets[item.id]?.isEmpty ?? true),
                      !inflight.values.contains(where: { $0.itemID == item.id }),
                      let last = lastProgressAt[item.id],
                      now.timeIntervalSince(last) > 180 {
                fail(item.id, message: "تأخر بدء الرفع، إعادة محاولة",
                     retryable: true)
            }
        }
        processQueue()
    }

    /// Still the same live upload? Pause/remove/fail during an await
    /// (hashing, init, status, complete) must stop this attempt from
    /// creating tasks or marking the item done behind the user. The
    /// generation check matters when a retry has already restarted
    /// the item (state/active look live again, but they belong to the
    /// new attempt — the old one must not create duplicate tasks).
    private func isStillActive(_ itemID: UUID, generation: Int? = nil) -> Bool {
        items.first(where: { $0.id == itemID })?.state == .uploading
            && activeItemIDs.contains(itemID)
            && (generation == nil
                || (scheduleGeneration[itemID] ?? 0) == generation)
    }

    /// Finish SHA-256 after a large upload has already started.
    /// A duplicate hit cancels the in-flight tasks; a miss is a no-op.
    private func hashAndMaybeSkip(itemID: UUID, localURL: URL, base: String,
                                  token: String, generation: Int) async {
        do {
            let hash = try await Task.detached(priority: .utility) {
                try FileHasher.sha256(of: localURL)
            }.value
            guard isStillActive(itemID, generation: generation) else { return }
            if items.first(where: { $0.id == itemID })?.contentHash == nil {
                updateItem(itemID) { $0.contentHash = hash }
                persist()
            }
            let alreadyInQueue = items.contains {
                $0.id != itemID && $0.contentHash == hash
                    && ($0.state == .done || $0.state == .duplicate)
            }
            let size = items.first(where: { $0.id == itemID })?.size ?? 0
            let name = items.first(where: { $0.id == itemID })?.name ?? ""
            // `await` cannot sit inside `||` — Swift treats that as an
            // autoclosure, which does not support concurrency.
            let existsRemotely = await APIClient.existsOnServer(
                base: base, token: token, hash: hash, size: size)
            if alreadyInQueue || UploadedRegistry.contains(hash: hash)
                || existsRemotely {
                guard isStillActive(itemID, generation: generation) else { return }
                UploadedRegistry.record(hash: hash, name: name, size: size)
                cancelTasks(for: itemID)
                markDuplicate(itemID)
            }
        } catch {
            // Hash failure must not kill a live transfer; verification
            // retries the fingerprint before the inbox copy is deleted.
        }
    }

    private func startUpload(itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, activeItemIDs.contains(itemID) else { return }
        if item.awaitingVerification == true {
            await verifyStored(itemID)
            return
        }
        let generation = scheduleGeneration[itemID] ?? 0
        guard let token = KeychainStore.appToken, !token.isEmpty else {
            fail(itemID, message: APIError.notConfigured.localizedDescription, retryable: false)
            return
        }
        do {
            // Resolve the route WHILE hashing: the LAN ping (up to 1s
            // away from home) used to run serially after the hash,
            // delaying every upload start for no reason.
            async let resolvedTask = resolveBase()
            // Dedup before transfer (Immich/Nextcloud pattern): fingerprint
            // locally, skip if this content was already uploaded. Small
            // files still hash first — SHA-256 of a photo is cheap.
            // Large files hash in parallel with the transfer so a 4 GB
            // video does not sit at 0% while the flash is read twice.
            if item.contentHash == nil, let localURL = item.localURL,
               item.size <= TransferSupport.hashBeforeUploadLimit {
                let hash = try await Task.detached(priority: .userInitiated) {
                    try FileHasher.sha256(of: localURL)
                }.value
                updateItem(itemID) { $0.contentHash = hash }
                persist()
            }
            let hash = items.first(where: { $0.id == itemID })?.contentHash
            if let hash {
                let alreadyInQueue = items.contains {
                    $0.id != itemID && $0.contentHash == hash
                        && ($0.state == .done || $0.state == .duplicate)
                }
                if alreadyInQueue || UploadedRegistry.contains(hash: hash) {
                    markDuplicate(itemID)
                    return
                }
            }
            guard isStillActive(itemID, generation: generation) else { return }
            let resolved = try await resolvedTask
            connection = resolved.kind
            lastProgressAt[itemID] = Date()
            guard isStillActive(itemID, generation: generation) else { return }
            // Dedup probe must not gate the first byte. A hit cancels
            // the in-flight transfer; a miss/timeout just uploads.
            if let hash {
                let base = resolved.base
                let size = item.size
                let name = item.name
                Task { [weak self] in
                    let exists = await APIClient.existsOnServer(
                        base: base, token: token, hash: hash, size: size)
                    guard let self, exists,
                          self.isStillActive(itemID, generation: generation)
                    else { return }
                    UploadedRegistry.record(hash: hash, name: name, size: size)
                    self.cancelTasks(for: itemID)
                    self.markDuplicate(itemID)
                }
            } else if item.size > TransferSupport.hashBeforeUploadLimit,
                      let localURL = item.localURL {
                // Large file: hash while bytes fly, then probe.
                Task { [weak self] in
                    await self?.hashAndMaybeSkip(
                        itemID: itemID, localURL: localURL,
                        base: resolved.base, token: token,
                        generation: generation)
                }
            }
            // Fresh snapshot: the entry copy may predate an edit.
            guard let fresh = items.first(where: { $0.id == itemID }),
                  isStillActive(itemID, generation: generation) else { return }
            lastProgressAt[itemID] = Date()
            if fresh.isChunked {
                try await startChunked(item: fresh, base: resolved.base,
                                       token: token, generation: generation)
            } else {
                try startOneShot(item: fresh, base: resolved.base, token: token)
            }
        } catch let error as APIError {
            // A stale attempt (paused/watchdog-failed, then retried)
            // must not fail the attempt that replaced it.
            guard (scheduleGeneration[itemID] ?? 0) == generation else { return }
            fail(itemID, message: APIClient.friendly(error), retryable: error.isRetryable)
        } catch {
            guard (scheduleGeneration[itemID] ?? 0) == generation else { return }
            fail(itemID, message: APIClient.friendly(error), retryable: true)
        }
    }

    private func startOneShot(item: UploadItem, base: String, token: String) throws {
        guard let localURL = item.localURL,
              FileManager.default.fileExists(atPath: localURL.path),
              let request = APIClient.oneShotRequest(base: base, token: token, item: item)
        else { throw APIError.badResponse }
        let task = session.uploadTask(with: request, fromFile: localURL)
        let meta = TaskMeta(itemID: item.id, kind: .oneShot, offset: 0, length: item.size)
        task.taskDescription = meta.encoded
        // Small files jump the daemon queue ahead of a big file's chunk
        // backlog: finishing ten photos feels faster than inching one
        // video, and total bytes moved are the same.
        task.priority = URLSessionTask.highPriority
        task.countOfBytesClientExpectsToSend = item.size
        inflight[task.taskIdentifier] = meta
        task.resume()
    }

    private func startChunked(item: UploadItem, base: String, token: String,
                              generation: Int) async throws {
        var current = item
        if current.uploadID == nil {
            let initResult = try await APIClient.initUpload(base: base, token: token, item: current)
            current.uploadID = initResult.uploadID
            // Server advertises 8 MiB; it accepts 16 MiB. Use the
            // larger piece unless a later 413 forces a fallback.
            let chunk = TransferSupport.preferredUploadChunkSize(
                advertised: initResult.chunkSize)
            current.chunkSize = chunk
            updateItem(item.id) {
                $0.uploadID = initResult.uploadID
                $0.chunkSize = chunk
            }
            persist()
        }
        guard let uploadID = current.uploadID else { throw APIError.badResponse }

        // Resume: ask the server which ranges it already has. A chunk counts
        // as done only if a received range fully covers it; a partially
        // received chunk is re-sent whole (server overwrites at X-Offset).
        let status = try await APIClient.status(base: base, token: token, uploadID: uploadID)
        let completed = current.allChunkOffsets.filter { offset in
            let end = offset + current.chunkLength(at: offset)
            return status.ranges.contains { range in
                range.count >= 2 && range[0] <= offset && range[1] >= end
            }
        }
        updateItem(item.id) {
            $0.completedOffsets = completed
            $0.bytesSent = completed.reduce(Int64(0)) { $0 + current.chunkLength(at: $1) }
        }
        persist()
        lastProgressAt[item.id] = Date()
        guard isStillActive(item.id, generation: generation) else { return }
        pendingChunkOffsets[item.id] = current.allChunkOffsets.filter { !completed.contains($0) }
        scheduleChunks(itemID: item.id, base: base, token: token)
    }

    private func scheduleChunks(itemID: UUID, base: String, token: String) {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, activeItemIDs.contains(itemID),
              item.uploadID != nil, item.localURL != nil else { return }
        // A slicing loop already owns this item; it re-reads pending
        // offsets each batch. Still record the request: if that loop
        // belongs to a stale generation (pause→resume), it will exit
        // without scheduling, and this replay is what restarts work.
        guard !slicingInFlight.contains(itemID) else {
            deferredSchedule[itemID] = (base, token)
            return
        }

        let pending = pendingChunkOffsets[itemID] ?? []
        let runningChunks = inflight.values.filter { $0.itemID == itemID && $0.kind == .chunk }.count
        // Saver speed cap: one chunk at a time, paced so the average
        // stays near the limit (URLSession has no native throttle).
        let limitKBps = AutoBackupStore.speedLimitKBps
        if limitKBps > 0 {
            if pending.isEmpty, runningChunks == 0,
               !inflight.values.contains(where: { $0.itemID == itemID }) {
                // Resume found every range already on the server.
                Task { await finishChunked(itemID: itemID, base: base, token: token) }
                return
            }
            guard runningChunks == 0, let first = pending.first else { return }
            let chunkSeconds = Double(item.chunkLength(at: first))
                / Double(limitKBps * 1024)
            let wait = chunkSeconds - Date().timeIntervalSince(lastChunkStartedAt)
            if wait > 0.5 {
                Task {
                    try? await Task.sleep(for: .seconds(wait))
                    self.scheduleChunks(itemID: itemID, base: base, token: token)
                }
                return
            }
            sliceAndStart(itemID: itemID, offsets: [first],
                          base: base, token: token, capped: true)
            return
        }
        // No speed cap: create every remaining chunk task so the
        // background daemon owns the whole file after the user leaves.
        // Slicing used to copy the ENTIRE file synchronously on the
        // main actor before returning — a 1GB video froze the UI (and
        // starved progress callbacks) for the whole copy. Now slices
        // run off-main, 6-wide, and each task starts as its slice
        // lands; the generation guard stops a paused/removed/failed
        // item's loop from creating tasks behind the user's back.
        guard !pending.isEmpty else {
            if !inflight.values.contains(where: { $0.itemID == itemID }) {
                Task { await finishChunked(itemID: itemID, base: base, token: token) }
            }
            return
        }
        sliceAndStart(itemID: itemID, offsets: pending,
                      base: base, token: token, capped: false)
    }

    /// Slice `offsets` off the main actor and start each upload the
    /// moment THAT slice lands. The previous loop waited for a whole
    /// batch of slices before the first byte moved. Offsets stay in
    /// pendingChunkOffsets until their task exists, so the completion
    /// handler can never declare the file finished mid-slicing.
    private func sliceAndStart(itemID: UUID, offsets: [Int64],
                               base: String, token: String, capped: Bool) {
        slicingInFlight.insert(itemID)
        let generation = scheduleGeneration[itemID] ?? 0
        Task { [weak self] in
            guard let self else { return }
            let window = capped ? 1 : SharedConstants.maxParallelChunks
            var sliceError: Error?

            await withTaskGroup(of: (Int64, Int64, Result<URL, Error>).self) { group in
                var claimed: Set<Int64> = []
                var queue = offsets
                var active = 0

                // Nested functions inside withTaskGroup are nonisolated,
                // so the next batch is chosen on the MainActor helper.
                for slice in self.nextSliceBatch(
                    itemID: itemID, generation: generation, window: window,
                    active: active, queue: &queue, claimed: &claimed) {
                    active += 1
                    let localURL = slice.localURL
                    let offset = slice.offset
                    let length = slice.length
                    group.addTask {
                        do {
                            let url = try Self.sliceChunk(
                                of: localURL, itemID: itemID,
                                offset: offset, length: length)
                            return (offset, length, .success(url))
                        } catch {
                            return (offset, length, .failure(error))
                        }
                    }
                }
                while active > 0, let finished = await group.next() {
                    active -= 1
                    let (offset, length, result) = finished
                    switch result {
                    case .failure(let error):
                        sliceError = error
                    case .success(let chunkURL):
                        guard self.scheduleGeneration[itemID] ?? 0 == generation,
                              let item = self.items.first(where: { $0.id == itemID }),
                              item.state == .uploading,
                              self.activeItemIDs.contains(itemID),
                              let uploadID = item.uploadID else {
                            self.deleteChunkFile(chunkURL.lastPathComponent)
                            continue
                        }
                        guard let request = APIClient.chunkRequest(
                            base: base, token: token, uploadID: uploadID,
                            offset: offset)
                        else {
                            sliceError = APIError.badResponse
                            self.deleteChunkFile(chunkURL.lastPathComponent)
                            continue
                        }
                        let task = self.session.uploadTask(with: request,
                                                           fromFile: chunkURL)
                        let meta = TaskMeta(itemID: itemID, kind: .chunk,
                                            offset: offset, length: length,
                                            chunkFileName: chunkURL.lastPathComponent)
                        task.taskDescription = meta.encoded
                        task.priority = URLSessionTask.highPriority
                        task.countOfBytesClientExpectsToSend = length
                        self.inflight[task.taskIdentifier] = meta
                        self.lastChunkStartedAt = Date()
                        task.resume()
                        self.pendingChunkOffsets[itemID]?.removeAll { $0 == offset }
                    }
                    if capped || sliceError != nil { continue }
                    let remaining = (self.pendingChunkOffsets[itemID] ?? [])
                        .filter { !claimed.contains($0) && !queue.contains($0) }
                    queue.append(contentsOf: remaining)
                    for slice in self.nextSliceBatch(
                        itemID: itemID, generation: generation, window: window,
                        active: active, queue: &queue, claimed: &claimed) {
                        active += 1
                        let localURL = slice.localURL
                        let nextOffset = slice.offset
                        let nextLength = slice.length
                        group.addTask {
                            do {
                                let url = try Self.sliceChunk(
                                    of: localURL, itemID: itemID,
                                    offset: nextOffset, length: nextLength)
                                return (nextOffset, nextLength, .success(url))
                            } catch {
                                return (nextOffset, nextLength, .failure(error))
                            }
                        }
                    }
                }
            }

            if let sliceError {
                self.slicingInFlight.remove(itemID)
                if self.scheduleGeneration[itemID] ?? 0 == generation {
                    self.fail(itemID, message: APIClient.friendly(sliceError),
                              retryable: true)
                }
                self.replayDeferredSchedule(itemID: itemID)
                return
            }
            self.slicingInFlight.remove(itemID)
            if self.replayDeferredSchedule(itemID: itemID) { return }
            if self.scheduleGeneration[itemID] ?? 0 == generation,
               (self.pendingChunkOffsets[itemID]?.isEmpty ?? true),
               !self.inflight.values.contains(where: { $0.itemID == itemID }),
               self.items.first(where: { $0.id == itemID })?.state == .uploading {
                await self.finishChunked(itemID: itemID, base: base, token: token)
            }
        }
    }

    /// Next chunk files to slice, capped by the in-flight window.
    /// Lives on the MainActor so the task-group closure does not need
    /// a nested function (those are nonisolated and cannot read the queue).
    private func nextSliceBatch(itemID: UUID, generation: Int, window: Int,
                                active: Int, queue: inout [Int64],
                                claimed: inout Set<Int64>)
        -> [(offset: Int64, length: Int64, localURL: URL)] {
        guard scheduleGeneration[itemID] ?? 0 == generation,
              let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading,
              activeItemIDs.contains(itemID),
              let localURL = item.localURL else { return [] }
        var batch: [(offset: Int64, length: Int64, localURL: URL)] = []
        var slots = active
        while slots < window, !queue.isEmpty {
            let offset = queue.removeFirst()
            claimed.insert(offset)
            batch.append((offset, item.chunkLength(at: offset), localURL))
            slots += 1
        }
        return batch
    }

    /// Replay a schedule request that arrived mid-slicing. Returns
    /// true when one was replayed (it re-checks all guards itself).
    @discardableResult
    private func replayDeferredSchedule(itemID: UUID) -> Bool {
        guard let deferred = deferredSchedule.removeValue(forKey: itemID)
        else { return false }
        scheduleChunks(itemID: itemID, base: deferred.base, token: deferred.token)
        return true
    }

    private func finishChunked(itemID: UUID, base: String, token: String) async {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, let uploadID = item.uploadID else { return }
        do {
            let jobID = try await APIClient.complete(base: base, token: token, uploadID: uploadID)
            // Paused/removed while completing: server has the file,
            // but do not delete the local copy or override the user.
            // Resume re-runs status+complete idempotently.
            guard isStillActive(itemID) else { return }
            beginVerification(itemID, jobID: jobID)
        } catch let error as APIError {
            // 404 here usually means the server forgot the upload (restart /
            // expiry): drop upload_id so the retry starts a fresh init.
            if case .http(let code, _) = error, code == 404 {
                updateItem(itemID) { $0.uploadID = nil; $0.completedOffsets = [] }
            }
            fail(itemID, message: APIClient.friendly(error), retryable: error.isRetryable)
        } catch {
            fail(itemID, message: APIClient.friendly(error), retryable: true)
        }
    }

    // MARK: - Completion / failure

    private func markDuplicate(_ itemID: UUID) {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading else { return }
        updateItem(itemID) {
            $0.state = .duplicate
            $0.bytesSent = $0.size
            $0.errorMessage = nil
        }
        deleteLocalFiles(for: item)
        completeBackupAssetIfReady(item)
        activeItemIDs.remove(itemID)
        gateOverrides.remove(itemID)
        lastProgressAt[itemID] = nil
        clearSpeed(itemID)
        persist()
        updateLiveActivity(force: true)
        updateWidgetSnapshot(force: true)
        processQueue()
    }

    /// Transfer finished and the server accepted the job. Keep the
    /// inbox copy until `/api/app/exists` or the files list reports
    /// the file as verified — `complete` only queues encrypt/verify.
    private func beginVerification(_ itemID: UUID, jobID: String?) {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading else { return }
        updateItem(itemID) {
            $0.awaitingVerification = true
            $0.serverJobID = jobID ?? $0.serverJobID
            $0.bytesSent = $0.size
            $0.errorMessage = nil
        }
        lastProgressAt[itemID] = Date()
        persist()
        refreshWaitReasons()
        Task { await self.ensureHashThenVerify(itemID) }
    }

    /// Large files may finish the wire transfer before SHA-256 does.
    /// Verification needs the fingerprint, so wait for it here rather
    /// than hashing before the first byte.
    private func ensureHashThenVerify(_ itemID: UUID) async {
        if items.first(where: { $0.id == itemID })?.contentHash == nil,
           let url = items.first(where: { $0.id == itemID })?.localURL {
            if let hash = try? await Task.detached(priority: .userInitiated, operation: {
                try FileHasher.sha256(of: url)
            }).value {
                updateItem(itemID) { $0.contentHash = hash }
                persist()
            }
        }
        await verifyStored(itemID)
    }

    private func verifyStored(_ itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading,
              item.awaitingVerification == true else { return }
        guard !verifyingInFlight.contains(itemID) else { return }
        verifyingInFlight.insert(itemID)
        defer { verifyingInFlight.remove(itemID) }
        guard let token = KeychainStore.appToken, !token.isEmpty else { return }
        do {
            let resolved = try await resolveBase()
            var exists = false
            if let hash = item.contentHash {
                exists = await APIClient.existsOnServer(
                    base: resolved.base, token: token, hash: hash, size: item.size)
            }
            var listed: [(name: String, folder: String, size: Int64, verified: Bool)] = []
            if !exists, let remote = try? await APIClient.fetchFiles(
                base: resolved.base, token: token) {
                listed = remote.files.map {
                    (name: $0.name, folder: $0.folder, size: $0.size, verified: $0.verified)
                }
            }
            guard items.first(where: { $0.id == itemID })?.awaitingVerification == true,
                  items.first(where: { $0.id == itemID })?.state == .uploading
            else { return }
            if UploadVerification.isConfirmed(
                hash: item.contentHash, existsOnServer: exists, files: listed,
                itemName: item.name, itemFolder: item.folder, itemSize: item.size) {
                markDone(itemID)
                return
            }
            // Still unverified: keep the local copy and try again on
            // the next watchdog tick. A long stall becomes a retryable
            // failure so the user can resume without losing the file.
            if let started = lastProgressAt[itemID],
               Date().timeIntervalSince(started) > 30 * 60 {
                fail(itemID, message: "الخادم لم يوثّق الملف بعد", retryable: true)
            }
        } catch {
            if let started = lastProgressAt[itemID],
               Date().timeIntervalSince(started) > 30 * 60 {
                fail(itemID, message: APIClient.friendly(error), retryable: true)
            }
        }
    }

    private func markDone(_ itemID: UUID) {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading else { return }
        updateItem(itemID) {
            $0.state = .done
            $0.bytesSent = $0.size
            $0.errorMessage = nil
            $0.awaitingVerification = nil
            $0.serverJobID = nil
        }
        deleteLocalFiles(for: item)
        completeBackupAssetIfReady(item)
        activeItemIDs.remove(itemID)
        if let hash = item.contentHash {
            UploadedRegistry.record(hash: hash, name: item.name, size: item.size)
        }
        gateOverrides.remove(itemID)
        lastProgressAt[itemID] = nil
        finishedThisSession += 1
        if item.isAutoBackup == true { finishedAutoThisSession += 1 }
        completionTick += 1
        clearSpeed(itemID)
        persist()
        Task { await refreshConnection() }  // stats card stays honest
        updateLiveActivity(force: true)
        updateWidgetSnapshot(force: true)
        if !hasActiveWork {
            if finishedAutoThisSession > 0
                && finishedAutoThisSession == finishedThisSession {
                notifyAutoBackupDone(count: finishedAutoThisSession)
            } else {
                notifyCompletion(count: finishedThisSession)
            }
            endLiveActivity()
        }
        processQueue()
    }

    private func fail(_ itemID: UUID, message: String, retryable: Bool) {
        // A late failure from an attempt the user already paused,
        // removed or completed must not override that decision.
        if let state = items.first(where: { $0.id == itemID })?.state,
           state == .paused || state == .done || state == .duplicate {
            return
        }
        scheduleGeneration[itemID, default: 0] += 1
        cancelTasks(for: itemID)
        pendingChunkOffsets[itemID] = nil
        activeItemIDs.remove(itemID)
        // A LAN failure may just mean we left home Wi-Fi: force re-resolution
        // (tunnel) on the next attempt.
        if baseCache?.kind == .lan {
            baseCache = nil
            APIClient.invalidateResolvedBase()
        }

        guard let item = items.first(where: { $0.id == itemID }) else { return }
        let maxRetries = 8
        if retryable && item.retryCount < maxRetries {
            let attempt = item.retryCount + 1
            let delay = min(60.0, pow(2.0, Double(attempt))) + Double.random(in: 0...1)
            retryAfter[itemID] = Date().addingTimeInterval(delay)
            updateItem(itemID) {
                $0.state = .queued
                $0.retryCount = attempt
                $0.errorMessage = message
                $0.awaitingVerification = nil
                if !$0.isChunked { $0.bytesSent = 0 }
            }
            persist()
            // No private sleep timer here: processQueue below arms
            // the shared wake-up for retryAfter (and re-arms it after
            // a relaunch, which a Task.sleep here never survived).
        } else {
            gateOverrides.remove(itemID)
            lastProgressAt[itemID] = nil
            clearSpeed(itemID)
            updateItem(itemID) {
                $0.state = .failed
                $0.errorMessage = message
                $0.awaitingVerification = nil
            }
            persist()
            notifyFailure(name: item.name)
            updateLiveActivity(force: true)
            updateWidgetSnapshot(force: true)
        }
        processQueue()
    }

    // MARK: - Helpers

    private func resolveBase() async throws -> (base: String, kind: ConnectionKind) {
        if let cache = baseCache, Date().timeIntervalSince(cache.date) < 60 {
            return (cache.base, cache.kind)
        }
        let resolved = try await APIClient.resolveBaseURL()
        baseCache = (resolved.base, resolved.kind, Date())
        return resolved
    }

    /// Stream-copy one chunk of the source file into a temp file the
    /// background session can upload. 8 MiB buffer: flat memory, fewer
    /// syscalls. Nonisolated + static so slicing runs off the main actor.
    private nonisolated static func sliceChunk(of source: URL, itemID: UUID,
                                               offset: Int64,
                                               length: Int64) throws -> URL {
        guard let tmpDir = SharedConstants.chunkTmpURL else { throw APIError.badResponse }
        let destination = tmpDir.appendingPathComponent("\(itemID.uuidString)-\(offset).part")
        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? reader.close(); try? writer.close() }
        // FileHandle(forWritingTo:) does not truncate: if the remove
        // above failed (previous task still holding the file), stale
        // trailing bytes would make the chunk longer than `length`.
        try writer.truncate(atOffset: 0)
        try reader.seek(toOffset: UInt64(offset))
        var remaining = length
        while remaining > 0 {
            let step = Int(min(Int64(8 * 1024 * 1024), remaining))
            guard let data = try reader.read(upToCount: step), !data.isEmpty else { break }
            try writer.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
        guard remaining == 0 else {
            // Source shrank mid-slice: a short chunk would corrupt
            // the server-side ranges. Fail and let retry re-slice.
            try? writer.close()
            try? FileManager.default.removeItem(at: destination)
            throw APIError.badResponse
        }
        return destination
    }

    private func cancelTasks(for itemID: UUID) {
        let ids = inflight.filter { $0.value.itemID == itemID }.map { $0.key }
        guard !ids.isEmpty else { return }
        session.getAllTasks { tasks in
            for task in tasks where ids.contains(task.taskIdentifier) {
                task.cancel()
            }
        }
        for id in ids {
            if let meta = inflight[id], let name = meta.chunkFileName {
                deleteChunkFile(name)
            }
            inflight[id] = nil
            inflightSent[id] = nil
            responseData[id] = nil
        }
    }

    private func deleteChunkFile(_ name: String) {
        guard let url = SharedConstants.chunkTmpURL?.appendingPathComponent(name) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func deleteLocalFiles(for item: UploadItem) {
        if let url = item.localURL { try? FileManager.default.removeItem(at: url) }
        if let tmpDir = SharedConstants.chunkTmpURL,
           let files = try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path) {
            for file in files where file.hasPrefix(item.id.uuidString) {
                try? FileManager.default.removeItem(at: tmpDir.appendingPathComponent(file))
            }
        }
    }

    private func updateItem(_ id: UUID, _ mutate: (inout UploadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
    }

    /// Live Photo backup enqueues the still AND the paired video
    /// under the same PhotoKit id. Completing the first item must
    /// not mark the asset done while its sibling is still queued.
    private func completeBackupAssetIfReady(_ item: UploadItem) {
        guard let assetID = item.sourceAssetID else { return }
        let unfinished = items.contains {
            $0.sourceAssetID == assetID
                && $0.state != .done && $0.state != .duplicate
        }
        if !unfinished {
            BackupAssetStore.markCompleted(assetID)
        }
    }

    private func persist() { items = QueueStore.save(items) }

    /// Coalesced persist for high-frequency progress state (chunk
    /// acknowledgements): encoding + coordinated atomic write of the
    /// whole queue on the main actor per chunk completion is pure
    /// frame-drop. Losing the last second of completedOffsets to a
    /// process death is harmless — resume re-derives them from the
    /// server's received ranges. User actions and terminal states
    /// still persist() immediately.
    private func persistSoon() {
        persistSoonTask?.cancel()
        persistSoonTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.persist()
        }
    }

    /// Merge items appended by the other process (Share Extension) without
    /// clobbering in-memory progress of items this process owns.
    private func mergePersistedQueue() {
        let persisted = QueueStore.load()
        let known = Set(items.map { $0.id })
        let additions = persisted.filter { !known.contains($0.id) }
        if !additions.isEmpty { items.append(contentsOf: additions) }
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notifyCompletion(count: Int) {
        let content = UNMutableNotificationContent()
        content.title = "RafiDrive"
        content.body = count == 1 ? "اكتمل الرفع" : "اكتمل رفع \(count) ملفات"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "rafidrive-done-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func notifyAutoBackupDone(count: Int) {
        let content = UNMutableNotificationContent()
        content.title = "RafiDrive"
        content.body = count == 1
            ? "اكتمل النسخ التلقائي — ملف جديد محفوظ"
            : "اكتمل النسخ التلقائي — \(count) ملفات جديدة محفوظة"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "rafidrive-autobackup-\(UUID().uuidString)",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func notifyFailure(name: String) {
        let content = UNMutableNotificationContent()
        content.title = "RafiDrive"
        content.body = "فشل رفع \(name)"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "rafidrive-failed-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Live Activity + Widget

    private func activityState() -> UploadActivityAttributes.ContentState {
        let current = items.first { $0.state == .uploading }
        let sent = items.reduce(Int64(0)) { $0 + min($1.bytesSent, $1.size) }
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        return UploadActivityAttributes.ContentState(
            progress: totalProgress,
            currentName: current?.name ?? "",
            doneCount: doneCount,
            totalCount: items.count,
            bytesText: "\(ByteFormat.string(sent)) / \(ByteFormat.string(total))",
            speedText: totalSpeed > 1024
                ? "\(ByteFormat.string(Int64(totalSpeed)))/ث" : "")
    }

    /// Keep the lock-screen Live Activity only while the queue still
    /// has queued/uploading work. Idle, cancelled, or relaunched-empty
    /// must dismiss every orphan — including activities this process
    /// never stored in `liveActivity`.
    func reconcileLiveActivity() {
        #if !APP_EXTENSION
        if hasActiveWork {
            startLiveActivityIfNeeded()
            updateLiveActivity(force: true)
        } else {
            endLiveActivity()
            updateWidgetSnapshot(force: true)
        }
        #endif
    }

    // Live Activities are app-only: Activity.request/update/end are not
    // available to app extensions (APPLICATION_EXTENSION_API_ONLY), and the
    // Share Extension must not try to start one anyway. The widget snapshot
    // below still updates from the extension.
    private func startLiveActivityIfNeeded() {
        #if !APP_EXTENSION
        guard hasActiveWork,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // Adopt an activity left by a previous process instead of
        // stacking a second one and orphaning the stale first.
        if liveActivity == nil,
           let existing = Activity<UploadActivityAttributes>.activities.first {
            liveActivity = existing
        }
        if liveActivity != nil {
            updateLiveActivity(force: true)
            return
        }
        // ActivityKit requires the app to be in the foreground to start an
        // activity (push-started activities need a paid APNs setup).
        guard UIApplication.shared.applicationState == .active else { return }
        let attributes = UploadActivityAttributes()
        let content = ActivityContent(
            state: activityState(),
            staleDate: Date().addingTimeInterval(15 * 60))
        liveActivity = try? Activity.request(attributes: attributes, content: content,
                                             pushType: nil)
        #endif
    }

    private func updateLiveActivity(force: Bool = false) {
        #if !APP_EXTENSION
        if liveActivity == nil {
            liveActivity = Activity<UploadActivityAttributes>.activities.first
        }
        guard let activity = liveActivity else { return }
        guard force || Date().timeIntervalSince(lastActivityUpdate) > 1 else { return }
        lastActivityUpdate = Date()
        let content = ActivityContent(
            state: activityState(),
            staleDate: Date().addingTimeInterval(15 * 60))
        Task { await activity.update(content) }
        #endif
    }

    private func endLiveActivity() {
        #if !APP_EXTENSION
        // End EVERY upload activity, not just the in-memory handle.
        // After a kill/relaunch the handle is nil while the lock
        // screen banner (80%, 48/61, …) is still on screen.
        let activities = Activity<UploadActivityAttributes>.activities
        liveActivity = nil
        guard !activities.isEmpty else { return }
        let content = ActivityContent(state: activityState(), staleDate: Date())
        Task { @MainActor in
            // A new upload can start while end() is in flight. Ending
            // then would dismiss the banner of a live transfer.
            guard !self.hasActiveWork else {
                self.reconcileLiveActivity()
                return
            }
            for activity in activities {
                await activity.end(content, dismissalPolicy: .immediate)
            }
            // Anything that appeared after the snapshot above.
            for activity in Activity<UploadActivityAttributes>.activities
            where !self.hasActiveWork {
                await activity.end(content, dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    private func updateWidgetSnapshot(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastWidgetUpdate) > 5 else { return }
        lastWidgetUpdate = Date()
        let current = items.first { $0.state == .uploading }
        let lastDone = items.last { $0.state == .done }?.name ?? ""
        let status = current != nil ? "دا يرفع"
            : items.contains { $0.state == .queued } ? "بالانتظار"
            : failedCount > 0 ? "بيه فاشل" : "جاهز"
        // Idle widget must not keep the last 80% / 48/61 snapshot.
        if !hasActiveWork {
            WidgetSnapshot.write(progress: 0, done: 0, total: 0,
                                 currentName: "", lastDoneName: lastDone,
                                 statusText: status)
        } else {
            WidgetSnapshot.write(progress: totalProgress, done: doneCount,
                                 total: items.count, currentName: current?.name ?? "",
                                 lastDoneName: lastDone, statusText: status)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - URLSession delegate (called on a background queue)

extension UploadEngine: URLSessionTaskDelegate, URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didSendBodyData bytesSent: Int64,
                                totalBytesSent: Int64,
                                totalBytesExpectedToSend: Int64) {
        let identifier = task.taskIdentifier
        Task { @MainActor in
            guard self.inflight[identifier] != nil else { return }
            self.inflightSent[identifier] = totalBytesSent
            // didSendBodyData fires far more often than any screen can
            // repaint; publishing every callback mutated the @Published
            // items array and re-rendered the whole queue each time.
            // Record bytes always, publish at 4Hz — completion sets the
            // exact final value, so nothing is ever lost, just batched.
            let now = Date()
            guard now.timeIntervalSince(self.lastProgressPublish) >= 0.25
            else { return }
            self.lastProgressPublish = now
            // Publish every in-flight item, not just this callback's:
            // a global throttle window must not starve other items.
            var sentByItem: [UUID: Int64] = [:]
            for (taskID, sent) in self.inflightSent {
                guard let taskMeta = self.inflight[taskID] else { continue }
                sentByItem[taskMeta.itemID, default: 0] += sent
            }
            for (itemID, inflightTotal) in sentByItem {
                self.updateItem(itemID) { item in
                    let base = item.isChunked ? item.completedBytes : 0
                    item.bytesSent = min(item.size, base + inflightTotal)
                }
                self.lastProgressAt[itemID] = now
                self.sampleSpeed(itemID: itemID)
            }
            self.updateLiveActivity()
            self.updateWidgetSnapshot()
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive data: Data) {
        let identifier = dataTask.taskIdentifier
        Task { @MainActor in
            // Only small JSON/error bodies are expected; cap what we keep.
            var stored = self.responseData[identifier] ?? Data()
            if stored.count < 8192 { stored.append(data.prefix(8192 - stored.count)) }
            self.responseData[identifier] = stored
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        let identifier = task.taskIdentifier
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        let description = task.taskDescription
        Task { @MainActor in
            guard let meta = self.inflight[identifier]
                    ?? TaskMeta.decode(description) else { return }
            self.inflight[identifier] = nil
            self.inflightSent[identifier] = nil
            let body = self.responseData[identifier]
            self.responseData[identifier] = nil

            // Cancelled by pause/remove: state was already set by the caller.
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            guard let item = self.items.first(where: { $0.id == meta.itemID }),
                  item.state == .uploading else { return }

            if error == nil, let statusCode, (200..<300).contains(statusCode) {
                if meta.kind == .oneShot {
                    let jobID = APIClient.jobID(fromOneShotBody: body)
                    self.beginVerification(meta.itemID, jobID: jobID)
                } else {
                    if let name = meta.chunkFileName { self.deleteChunkFile(name) }
                    self.lastProgressAt[meta.itemID] = Date()
                    self.updateItem(meta.itemID) { item in
                        if !item.completedOffsets.contains(meta.offset) {
                            item.completedOffsets.append(meta.offset)
                        }
                        item.bytesSent = item.completedBytes
                    }
                    self.persistSoon()
                    self.updateLiveActivity()
                    // Pending offsets remain while slices are still
                    // being created (or on the speed-capped path);
                    // scheduleChunks no-ops if a slicing loop owns it.
                    if !(self.pendingChunkOffsets[meta.itemID]?.isEmpty ?? true),
                       let token = KeychainStore.appToken,
                       let resolved = try? await self.resolveBase() {
                        self.scheduleChunks(itemID: meta.itemID,
                                            base: resolved.base, token: token)
                    } else if !self.slicingInFlight.contains(meta.itemID),
                              !self.inflight.values.contains(where: { $0.itemID == meta.itemID }) {
                        // pendingChunkOffsets is in-memory only: after
                        // the app was killed and relaunched it is nil,
                        // and the old `?? false` meant finishChunked
                        // was NEVER called — the item stayed
                        // .uploading forever with every chunk on the
                        // server. Decide from persisted offsets.
                        let current = self.items.first { $0.id == meta.itemID }
                        let allDone = current.map {
                            Set($0.allChunkOffsets)
                                .isSubset(of: Set($0.completedOffsets))
                        } ?? false
                        if allDone,
                           let token = KeychainStore.appToken,
                           let resolved = try? await self.resolveBase() {
                            await self.finishChunked(itemID: meta.itemID,
                                                     base: resolved.base,
                                                     token: token)
                        } else if !allDone {
                            // Chunks were never created (killed
                            // mid-slicing / speed-capped): re-drive
                            // through status so only gaps are sent.
                            await self.startUpload(itemID: meta.itemID)
                        }
                    }
                }
                return
            }

            let message: String
            let retryable: Bool
            if let statusCode, error == nil {
                // 16 MiB pieces are accepted by current Kali; an older
                // server answers 413. Fall back to the advertised 8 MiB
                // and resume from the ranges already stored.
                if statusCode == 413, meta.kind == .chunk,
                   item.chunkSize > SharedConstants.defaultChunkSize {
                    self.cancelTasks(for: meta.itemID)
                    self.updateItem(meta.itemID) {
                        $0.chunkSize = SharedConstants.defaultChunkSize
                        $0.completedOffsets = []
                    }
                    self.persist()
                    await self.startUpload(itemID: meta.itemID)
                    return
                }
                let bodyText = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let apiError = APIError.http(statusCode, String(bodyText.prefix(200)))
                message = apiError.localizedDescription
                retryable = apiError.isRetryable
            } else {
                message = error.map { APIClient.friendly($0) } ?? "فشل الرفع"
                retryable = true
            }
            self.fail(meta.itemID, message: message, retryable: retryable)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.resumeQueue()
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}

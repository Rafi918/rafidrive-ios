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
/// - One file at a time; a chunked file sends up to 4 chunks in parallel.
/// - All data transfer runs on a background URLSession, so uploads continue
///   after leaving the app and survive process death (taskDescription
///   carries the queue metadata needed to re-attach on relaunch).
/// - Small files (<= 8 MiB) use the one-shot endpoint directly from the
///   inbox file. Large files are sliced into temp chunk files, because
///   background upload tasks must read from a file, not from memory.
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
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = SharedConstants.maxParallelChunks
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        items = QueueStore.load()
        // When Wi-Fi appears, gated auto-backup items can start.
        NetworkMonitor.shared.onChange = { [weak self] in
            Task { @MainActor in self?.processQueue() }
        }
        resumeQueue()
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
    func addFiles(urls: [URL], folder: String) async {
        var imported: [UploadItem] = []
        var failures: [String] = []
        for url in urls {
            let importTask = Task.detached(priority: .userInitiated) {
                try QueueStore.importFile(from: url, folder: folder)
            }
            do {
                imported.append(try await importTask.value)
            } catch {
                failures.append("\(url.lastPathComponent): \(APIClient.friendly(error))")
            }
        }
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
        pendingChunkOffsets[id] = nil
        cancelTasks(for: id)
        updateItem(id) { $0.state = .paused; $0.errorMessage = nil }
        activeItemIDs.remove(id)
        clearSpeed(id)
        persist()
        processQueue()
    }

    func resume(_ id: UUID) {
        retryAfter[id] = nil
        updateItem(id) { $0.state = .queued; $0.retryCount = 0; $0.errorMessage = nil }
        persist()
        processQueue()
    }

    func remove(_ id: UUID) {
        pendingChunkOffsets[id] = nil
        cancelTasks(for: id)
        if let item = items.first(where: { $0.id == id }) {
            deleteLocalFiles(for: item)
        }
        items.removeAll { $0.id == id }
        activeItemIDs.remove(id)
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
    }

    func clearDone() {
        items.removeAll { $0.state == .done || $0.state == .duplicate }
        finishedThisSession = 0
        finishedAutoThisSession = 0
        persist()
        updateWidgetSnapshot(force: true)
    }

    /// Called on launch, on foreground, and from the BGAppRefreshTask.
    func resumeQueue() {
        // Retry timers (Task.sleep) die with the process; after a
        // relaunch nothing may stay blocked behind a stale retryAfter.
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
                    self.updateItem(meta.itemID) { $0.state = .uploading }
                }
                let liveItemIDs = Set(self.inflight.values.map { $0.itemID })
                for index in self.items.indices
                where self.items[index].state == .uploading
                    && !liveItemIDs.contains(self.items[index].id)
                    && !self.activeItemIDs.contains(self.items[index].id) {
                    self.items[index].state = .queued
                }
                self.persist()
                if self.hasActiveWork { self.startLiveActivityIfNeeded() }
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
        let wifiBlocked = AutoBackupStore.wifiOnly && !NetworkMonitor.shared.isOnWiFi
        let chargingBlocked = AutoBackupStore.chargingOnly && !Self.isCharging
        let hour = Calendar.current.component(.hour, from: now)
        let nightBlocked = AutoBackupStore.nightOnly && !(hour >= 23 || hour < 6)
        let autoBlocked = wifiBlocked || chargingBlocked || nightBlocked
            || AutoBackupStore.travelMode
        let ready = items.filter {
            $0.state == .queued
                && !activeItemIDs.contains($0.id)
                && (retryAfter[$0.id] ?? .distantPast) <= now
                && !(autoBlocked && $0.isAutoBackup == true)
        }
        guard !ready.isEmpty else {
            if !hasActiveWork { endLiveActivity() }
            return
        }
        for next in ready {
            activeItemIDs.insert(next.id)
            updateItem(next.id) { $0.state = .uploading; $0.errorMessage = nil }
        }
        persist()
        startLiveActivityIfNeeded()
        for next in ready {
            Task { await startUpload(itemID: next.id) }
        }
    }

    private func startUpload(itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, activeItemIDs.contains(itemID) else { return }
        guard let token = KeychainStore.appToken, !token.isEmpty else {
            fail(itemID, message: APIError.notConfigured.localizedDescription, retryable: false)
            return
        }
        do {
            // Dedup before transfer (Immich/Nextcloud pattern): fingerprint
            // locally, skip if this content was already uploaded — checked
            // against the local registry, finished queue items, and an
            // optional server probe.
            if item.contentHash == nil, let localURL = item.localURL {
                let hash = try await Task.detached(priority: .utility) {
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
            let resolved = try await resolveBase()
            connection = resolved.kind
            if let hash,
               await APIClient.existsOnServer(base: resolved.base, token: token,
                                              hash: hash, size: item.size) {
                UploadedRegistry.record(hash: hash, name: item.name, size: item.size)
                markDuplicate(itemID)
                return
            }
            if item.isChunked {
                try await startChunked(item: item, base: resolved.base, token: token)
            } else {
                try startOneShot(item: item, base: resolved.base, token: token)
            }
        } catch let error as APIError {
            fail(itemID, message: APIClient.friendly(error), retryable: error.isRetryable)
        } catch {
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
        inflight[task.taskIdentifier] = meta
        task.resume()
    }

    private func startChunked(item: UploadItem, base: String, token: String) async throws {
        var current = item
        if current.uploadID == nil {
            let initResult = try await APIClient.initUpload(base: base, token: token, item: current)
            current.uploadID = initResult.uploadID
            current.chunkSize = initResult.chunkSize
            updateItem(item.id) {
                $0.uploadID = initResult.uploadID
                $0.chunkSize = initResult.chunkSize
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
        pendingChunkOffsets[item.id] = current.allChunkOffsets.filter { !completed.contains($0) }
        scheduleChunks(itemID: item.id, base: base, token: token)
    }

    private func scheduleChunks(itemID: UUID, base: String, token: String) {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, activeItemIDs.contains(itemID),
              let uploadID = item.uploadID, let localURL = item.localURL else { return }

        var pending = pendingChunkOffsets[itemID] ?? []
        let runningChunks = inflight.values.filter { $0.itemID == itemID && $0.kind == .chunk }.count
        // Saver speed cap: one chunk at a time, paced so the average
        // stays near the limit (URLSession has no native throttle).
        let limitKBps = AutoBackupStore.speedLimitKBps
        if limitKBps > 0, runningChunks == 0, let first = pending.first {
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
        }
        // No speed cap: create every remaining chunk task now so the
        // background daemon owns the whole file after the user leaves.
        // With a cap, keep the old one-at-a-time pacing.
        var slots = limitKBps > 0 ? 1 - runningChunks : Int.max
        while slots > 0, !pending.isEmpty {
            let offset = pending.removeFirst()
            let length = item.chunkLength(at: offset)
            do {
                let chunkURL = try sliceChunk(of: localURL, itemID: itemID,
                                              offset: offset, length: length)
                guard let request = APIClient.chunkRequest(
                    base: base, token: token, uploadID: uploadID, offset: offset)
                else { throw APIError.badResponse }
                let task = session.uploadTask(with: request, fromFile: chunkURL)
                let meta = TaskMeta(itemID: itemID, kind: .chunk, offset: offset,
                                    length: length, chunkFileName: chunkURL.lastPathComponent)
                task.taskDescription = meta.encoded
                inflight[task.taskIdentifier] = meta
                lastChunkStartedAt = Date()
                task.resume()
                slots -= 1
            } catch {
                pending.insert(offset, at: 0)
                pendingChunkOffsets[itemID] = pending
                fail(itemID, message: APIClient.friendly(error), retryable: true)
                return
            }
        }

        pendingChunkOffsets[itemID] = pending
        if pending.isEmpty,
           !inflight.values.contains(where: { $0.itemID == itemID }) {
            Task { await finishChunked(itemID: itemID, base: base, token: token) }
        }
    }

    private func finishChunked(itemID: UUID, base: String, token: String) async {
        guard let item = items.first(where: { $0.id == itemID }),
              item.state == .uploading, let uploadID = item.uploadID else { return }
        do {
            try await APIClient.complete(base: base, token: token, uploadID: uploadID)
            markDone(itemID)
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
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        updateItem(itemID) {
            $0.state = .duplicate
            $0.bytesSent = $0.size
            $0.errorMessage = nil
        }
        deleteLocalFiles(for: item)
        activeItemIDs.remove(itemID)
        clearSpeed(itemID)
        persist()
        updateLiveActivity(force: true)
        updateWidgetSnapshot(force: true)
        processQueue()
    }

    private func markDone(_ itemID: UUID) {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        updateItem(itemID) {
            $0.state = .done
            $0.bytesSent = $0.size
            $0.errorMessage = nil
        }
        deleteLocalFiles(for: item)
        activeItemIDs.remove(itemID)
        if let hash = item.contentHash {
            UploadedRegistry.record(hash: hash, name: item.name, size: item.size)
        }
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
        cancelTasks(for: itemID)
        pendingChunkOffsets[itemID] = nil
        activeItemIDs.remove(itemID)
        // A LAN failure may just mean we left home Wi-Fi: force re-resolution
        // (tunnel) on the next attempt.
        if baseCache?.kind == .lan { baseCache = nil }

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
                if !$0.isChunked { $0.bytesSent = 0 }
            }
            persist()
            Task {
                try? await Task.sleep(for: .seconds(delay))
                processQueue()
            }
        } else {
            clearSpeed(itemID)
            updateItem(itemID) { $0.state = .failed; $0.errorMessage = message }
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
    /// background session can upload. 1 MiB buffer: flat memory use.
    private func sliceChunk(of source: URL, itemID: UUID,
                            offset: Int64, length: Int64) throws -> URL {
        guard let tmpDir = SharedConstants.chunkTmpURL else { throw APIError.badResponse }
        let destination = tmpDir.appendingPathComponent("\(itemID.uuidString)-\(offset).part")
        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? reader.close(); try? writer.close() }
        try reader.seek(toOffset: UInt64(offset))
        var remaining = length
        while remaining > 0 {
            let step = Int(min(Int64(1024 * 1024), remaining))
            guard let data = try reader.read(upToCount: step), !data.isEmpty else { break }
            try writer.write(contentsOf: data)
            remaining -= Int64(data.count)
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

    private func persist() { QueueStore.save(items) }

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

    // Live Activities are app-only: Activity.request/update/end are not
    // available to app extensions (APPLICATION_EXTENSION_API_ONLY), and the
    // Share Extension must not try to start one anyway. The widget snapshot
    // below still updates from the extension.
    private func startLiveActivityIfNeeded() {
        #if !APP_EXTENSION
        guard liveActivity == nil,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // ActivityKit requires the app to be in the foreground to start an
        // activity (push-started activities need a paid APNs setup).
        guard UIApplication.shared.applicationState == .active else { return }
        let attributes = UploadActivityAttributes()
        let content = ActivityContent(state: activityState(), staleDate: nil)
        liveActivity = try? Activity.request(attributes: attributes, content: content,
                                             pushType: nil)
        #endif
    }

    private func updateLiveActivity(force: Bool = false) {
        #if !APP_EXTENSION
        guard let activity = liveActivity else { return }
        guard force || Date().timeIntervalSince(lastActivityUpdate) > 1 else { return }
        lastActivityUpdate = Date()
        let content = ActivityContent(state: activityState(), staleDate: nil)
        Task { await activity.update(content) }
        #endif
    }

    private func endLiveActivity() {
        #if !APP_EXTENSION
        guard let activity = liveActivity else { return }
        liveActivity = nil
        let content = ActivityContent(state: activityState(), staleDate: nil)
        Task {
            await activity.end(content, dismissalPolicy: .after(Date().addingTimeInterval(4)))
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
        WidgetSnapshot.write(progress: totalProgress, done: doneCount,
                             total: items.count, currentName: current?.name ?? "",
                             lastDoneName: lastDone, statusText: status)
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
            guard let meta = self.inflight[identifier] else { return }
            self.inflightSent[identifier] = totalBytesSent
            let inflightTotal = self.inflightSent
                .filter { self.inflight[$0.key]?.itemID == meta.itemID }
                .values.reduce(Int64(0), +)
            self.updateItem(meta.itemID) { item in
                let base = item.isChunked ? item.completedBytes : 0
                item.bytesSent = min(item.size, base + inflightTotal)
            }
            self.sampleSpeed(itemID: meta.itemID)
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
                    self.markDone(meta.itemID)
                } else {
                    if let name = meta.chunkFileName { self.deleteChunkFile(name) }
                    self.updateItem(meta.itemID) { item in
                        if !item.completedOffsets.contains(meta.offset) {
                            item.completedOffsets.append(meta.offset)
                        }
                        item.bytesSent = item.completedBytes
                    }
                    self.persist()
                    self.updateLiveActivity()
                    // All chunk tasks were created upfront; only the
                    // speed-capped path leaves pending offsets behind.
                    if !(self.pendingChunkOffsets[meta.itemID]?.isEmpty ?? true),
                       let token = KeychainStore.appToken,
                       let resolved = try? await self.resolveBase() {
                        self.scheduleChunks(itemID: meta.itemID,
                                            base: resolved.base, token: token)
                    } else if self.pendingChunkOffsets[meta.itemID]?.isEmpty ?? false,
                              !self.inflight.values.contains(where: { $0.itemID == meta.itemID }),
                              let token = KeychainStore.appToken,
                              let resolved = try? await self.resolveBase() {
                        await self.finishChunked(itemID: meta.itemID,
                                                 base: resolved.base, token: token)
                    }
                }
                return
            }

            let message: String
            let retryable: Bool
            if let statusCode, error == nil {
                let bodyText = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let apiError = APIError.http(statusCode, String(bodyText.prefix(200)))
                message = apiError.localizedDescription
                retryable = apiError.isRetryable
            } else {
                message = error?.localizedDescription ?? "فشل الرفع"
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

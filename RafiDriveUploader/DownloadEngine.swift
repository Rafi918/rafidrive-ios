import ActivityKit
import Combine
import CryptoKit
import Foundation
import UIKit
import UserNotifications

/// Background download engine — the mirror of UploadEngine.
///
/// Speed design (researched, see docs/DOWNLOAD_SPEED.md):
/// - Everything runs on a background URLSession (nsurlsessiond), so
///   downloads continue after leaving the app / locking the screen and
///   survive process death. Force-quit by swipe stops them, exactly
///   like uploads — iOS gives no way around that.
/// - Large files on Range-capable servers are split into parallel
///   segments (up to 6 download tasks, each with a Range header) on
///   the SAME background session, so segmentation keeps working in
///   the background. This beats per-connection throttling, which is
///   where single-stream downloads actually lose speed. Measured
///   elsewhere: parallel ranges give no gain on unthrottled hosts
///   and large gains on throttled ones, so we segment only when the
///   server proves Range support (HEAD probe + 206 validation) and
///   fall back to one stream otherwise.
/// - HTTP/2/3, connection reuse and multipath handover are left to
///   URLSession (it negotiates them; there is no faster public API).
/// - CRITICAL (fixed 2026-12-27, Rafi: download stops / weakens
///   hard on leaving the app): background tasks are created and
///   resume()d SYNCHRONOUSLY in the foreground on enqueue. iOS
///   treats any background-session task created while the app is
///   already backgrounded as discretionary and throttles/defers it
///   heavily, and a foreground HEAD probe gating task creation
///   meant leaving the app during the probe froze everything with
///   no task in the daemon at all. The probe now runs in parallel
///   and only upgrades a just-started single stream to segments
///   while still in the foreground; otherwise the single stream
///   simply continues in the background at full speed.
/// - Retries recreate the task immediately with earliestBeginDate
///   backoff (the daemon schedules it while we are suspended).
///   In-process Task.sleep timers freeze on suspension and stalled
///   segmented downloads after any transient segment error.
/// - Resume: single-stream via resumeData; segmented via finished
///   segment files on disk. Retry with exponential backoff.
/// - Any file type: no extension allow-list anywhere in the engine.

enum DownloadState: String, Codable {
    case queued, downloading, paused, done, failed

    var arabicLabel: String {
        switch self {
        case .queued: return "بالانتظار"
        case .downloading: return "ينزّل"
        case .paused: return "موقوف"
        case .done: return "اكتمل"
        case .failed: return "فشل"
        }
    }
}

struct DownloadSegment: Codable, Equatable {
    var start: Int64
    var end: Int64          // inclusive
    var received: Int64 = 0
    var done = false
    /// Resume blob from a cancelled/failed segment task, so a network
    /// drop restarts this segment from the same byte, not from zero.
    var resumeData: Data?
    var length: Int64 { end - start + 1 }
}

struct DownloadItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var urlString: String
    var name: String
    var state: DownloadState = .queued
    var totalBytes: Int64 = -1        // -1 = server did not say
    var bytesReceived: Int64 = 0
    var localFileName: String?        // inside Downloads/files
    var resumeData: Data?             // single-stream resume blob
    var segments: [DownloadSegment] = []
    var headers: [String: String] = [:]  // cookies/UA captured from browser
    var retryCount = 0
    var errorMessage: String?
    var sha256: String?
    var createdAt = Date()
    /// Strong ETag from the probe / first response. Segment requests
    /// send If-Range so a replaced file cannot assemble mixed bytes.
    var etag: String? = nil

    var isSegmented: Bool { !segments.isEmpty }
    var progress: Double {
        guard totalBytes > 0 else { return state == .done ? 1 : 0 }
        return min(1, Double(bytesReceived) / Double(totalBytes))
    }
    var localURL: URL? {
        guard let localFileName else { return nil }
        return DownloadEngine.filesDirectory.appendingPathComponent(localFileName)
    }
}

@MainActor
final class DownloadEngine: NSObject, ObservableObject {
    static let shared = DownloadEngine()
    static let sessionID = "me.devrafi.rafidrive.background-download"

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var speeds: [UUID: Double] = [:]
    @Published private(set) var completionTick = 0
    /// Saved links Rafi reuses (download pages he returns to).
    @Published private(set) var favorites: [String] = []

    var backgroundCompletionHandler: (() -> Void)?

    private var session: URLSession!
    /// taskIdentifier -> (item, segment index or -1 for single-stream)
    private var inflight: [Int: (itemID: UUID, segment: Int)] = [:]
    /// Latest bytes written per live task. Progress publish walks
    /// every in-flight item so one download cannot starve another.
    private var inflightWritten: [Int: Int64] = [:]
    private var speedSamples: [UUID: (bytes: Int64, date: Date)] = [:]
    private var lastProgressPublish = Date.distantPast
    private var assembling: Set<UUID> = []
    private var assembleAssertion: UIBackgroundTaskIdentifier = .invalid
    private var probing: Set<UUID> = []
    /// Delegate events whose MainActor handling has not finished;
    /// urlSessionDidFinishEvents must not call the system completion
    /// handler until these drain, or iOS suspends us mid-commit.
    private var pendingDelegateWork = 0
    /// Items switching single-stream -> segments; a late single
    /// finish for one of these is discarded, segments own the file.
    private var upgrading: Set<UUID> = []
    private var liveActivity: Activity<DownloadActivityAttributes>?
    private var lastActivityUpdate = Date.distantPast
    private var lastActivityPercent = -1

    // nonisolated: pure FileManager paths, read from DownloadItem
    // (nonisolated) and delegate contexts. FileManager is thread-safe.
    nonisolated static var downloadsDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = documents.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Locked-screen background wakes must still write here:
        // default complete protection would fail moves while locked.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path)
        return dir
    }
    nonisolated static var filesDirectory: URL {
        let dir = downloadsDirectory.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func partsDirectory(for id: UUID) -> URL {
        let dir = Self.downloadsDirectory
            .appendingPathComponent("parts", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var storeURL: URL {
        Self.downloadsDirectory.appendingPathComponent("downloads.json")
    }

    private override init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        // Low Data Mode must not throttle background downloads.
        config.allowsConstrainedNetworkAccess = true
        // waitsForConnectivity is ignored on background sessions
        // (the daemon always waits); multipath .handover needs an
        // entitlement we do not have. Both removed 2026-12-27.
        // 8 parallel segment connections per host. HTTP/2 hosts
        // multiplex them; HTTP/1.1 LAN hosts get real sockets.
        config.httpMaximumConnectionsPerHost = TransferSupport.connectionsPerHost
        config.networkServiceType = .responsiveData
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        items = load()
        favorites = loadFavorites()
        // Network back = wake waiting downloads immediately instead
        // of sitting out their backoff timer. NWPathMonitor is a
        // system callback, not polling: zero CPU while idle.
        NetworkMonitor.shared.addObserver { [weak self] online in
            guard online else { return }
            Task { @MainActor in self?.resumeWaitingForNetwork() }
        }
        // Adopt an activity from a previous process so completion
        // in a background relaunch can update/end it (otherwise the
        // island stayed frozen until the app was opened).
        liveActivity = Activity<DownloadActivityAttributes>.activities.first
        reattach()
        drainSharedURLs()
        reconcileLiveActivity()
    }

    // MARK: - Public API

    @discardableResult
    func enqueue(url: URL, suggestedName: String? = nil,
                 headers: [String: String] = [:],
                 knownTotal: Int64 = -1,
                 acceptsRanges: Bool = false,
                 etag: String? = nil) -> UUID {
        guard url.scheme == "http" || url.scheme == "https" else { return UUID() }
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.fileName(from: url)
        var item = DownloadItem(urlString: url.absoluteString, name: name)
        item.headers = headers
        item.etag = TransferSupport.strongETag(etag)
        if knownTotal > 0 { item.totalBytes = knownTotal }
        items.insert(item, at: 0)
        persist()
        requestNotificationPermission()
        // Tasks are created NOW, synchronously, in the foreground:
        // known size+Range (browser confirmation already probed)
        // goes straight to segments; anything else starts
        // single-stream immediately and may upgrade in parallel.
        if acceptsRanges, knownTotal >= TransferSupport.downloadSegmentThreshold {
            update(item.id) { $0.state = .downloading }
            makeSegments(item.id, total: knownTotal)
            persist()
            startLiveActivityIfNeeded()
            startMissingSegments(item.id)
            if item.etag == nil { captureETag(item.id) }
        } else {
            start(item.id)
        }
        return item.id
    }

    /// Called on scenePhase .background: persist + one final island
    /// update with current speed, so what Rafi sees after leaving
    /// is fresh, not whatever the last foreground tick left.
    func handleEnterBackground() {
        persist()
        refreshLiveActivity(force: true)
    }

    func pause(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .downloading || item.state == .queued else { return }
        update(id) { $0.state = .paused; $0.errorMessage = nil }
        speeds[id] = nil
        speedSamples[id] = nil
        let snapshot = inflight.filter { $0.value.itemID == id }
        let ids = Array(snapshot.keys)
        session.getAllTasks { [weak self] tasks in
            for task in tasks where ids.contains(task.taskIdentifier) {
                if let download = task as? URLSessionDownloadTask {
                    // Keep resumeData for single-stream AND segments so
                    // a pause restarts from the same byte, not zero.
                    let segment = snapshot[task.taskIdentifier]?.segment ?? -1
                    download.cancel(byProducingResumeData: { data in
                        Task { @MainActor in
                            if segment >= 0 {
                                self?.update(id) {
                                    if $0.segments.indices.contains(segment) {
                                        $0.segments[segment].resumeData = data
                                    }
                                }
                            } else {
                                self?.update(id) { $0.resumeData = data }
                            }
                            self?.persist()
                        }
                    })
                } else {
                    task.cancel()
                }
            }
        }
        for taskID in ids {
            inflight[taskID] = nil
            inflightWritten[taskID] = nil
        }
        persist()
        reconcileLiveActivity()
    }

    func resume(_ id: UUID) {
        update(id) { $0.state = .queued; $0.retryCount = 0; $0.errorMessage = nil }
        persist()
        start(id)
    }

    func cancel(_ id: UUID) {
        let ids = inflight.filter { $0.value.itemID == id }.map { $0.key }
        session.getAllTasks { tasks in
            for task in tasks where ids.contains(task.taskIdentifier) { task.cancel() }
        }
        for taskID in ids {
            inflight[taskID] = nil
            inflightWritten[taskID] = nil
        }
        if let item = items.first(where: { $0.id == id }), let url = item.localURL {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: partsDirectory(for: id))
        items.removeAll { $0.id == id }
        speeds[id] = nil
        persist()
        reconcileLiveActivity()
    }

    // MARK: - Favorites + shared URLs

    func toggleFavorite(_ urlString: String) {
        if favorites.contains(urlString) {
            favorites.removeAll { $0 == urlString }
        } else {
            favorites.insert(urlString, at: 0)
        }
        persistFavorites()
    }

    func isFavorite(_ urlString: String) -> Bool { favorites.contains(urlString) }

    private var favoritesURL: URL {
        Self.downloadsDirectory.appendingPathComponent("favorites.json")
    }
    private func loadFavorites() -> [String] {
        guard let data = try? Data(contentsOf: favoritesURL),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return decoded
    }
    private func persistFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            try? data.write(to: favoritesURL, options: .atomic)
        }
    }

    /// Enqueue URLs the Share Extension saved (Safari → Share →
    /// RafiDrive). Runs on launch and every foreground; without an
    /// App Group the extension writes to its own sandbox and this
    /// simply finds nothing — never an error.
    func drainSharedURLs() {
        let file = SharedConstants.pendingDownloadURLs
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        try? FileManager.default.removeItem(at: file)
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            if let url = URL(string: raw),
               url.scheme == "http" || url.scheme == "https" {
                enqueue(url: url)
            }
        }
    }

    func clearDone() {
        items.removeAll { $0.state == .done }
        persist()
        reconcileLiveActivity()
    }

    func eta(for item: DownloadItem) -> TimeInterval? {
        guard item.state == .downloading, item.totalBytes > 0,
              let speed = speeds[item.id], speed > 1024 else { return nil }
        return Double(max(0, item.totalBytes - item.bytesReceived)) / speed
    }

    var activeCount: Int {
        items.filter { $0.state == .downloading || $0.state == .queued }.count
    }

    // MARK: - Starting

    private func start(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .queued || item.state == .paused,
              !probing.contains(id),
              item.isSegmented
                || !inflight.values.contains(where: { $0.itemID == id })
        else { return }
        update(id) { $0.state = .downloading; $0.errorMessage = nil }
        persist()
        startLiveActivityIfNeeded()
        if item.isSegmented {
            startMissingSegments(id)
            return
        }
        // Background task FIRST, synchronously, while we are still
        // in the foreground (see header). The HEAD probe runs in
        // parallel and only upgrades to segments if it returns
        // while the app is active and little has arrived; if Rafi
        // leaves meanwhile, the single stream keeps downloading
        // in the daemon at full speed — never a frozen probe.
        startSingle(id)
        if item.resumeData == nil { probeUpgrade(id) }
    }

    private func captureETag(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.etag == nil, !probing.contains(id) else { return }
        probing.insert(id)
        Task { [weak self] in
            let probe = await Self.probe(item: item)
            guard let self else { return }
            self.probing.remove(id)
            guard let etag = probe?.etag,
                  self.items.first(where: { $0.id == id })?.state == .downloading
            else { return }
            self.update(id) { $0.etag = etag }
            self.persist()
        }
    }

    private func probeUpgrade(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              !probing.contains(id) else { return }
        probing.insert(id)
        Task { [weak self] in
            let probe = await Self.probe(item: item)
            guard let self else { return }
            self.probing.remove(id)
            guard let probe,
                  let current = self.items.first(where: { $0.id == id }),
                  current.state == .downloading, !current.isSegmented
            else { return }
            self.update(id) {
                if probe.total > 0 { $0.totalBytes = probe.total }
                if let name = probe.name, !$0.name.contains(".") {
                    $0.name = name
                }
            }
            self.persist()
            if let etag = probe.etag {
                self.update(id) { $0.etag = etag }
            }
            guard probe.acceptsRanges,
                  probe.total >= TransferSupport.downloadSegmentThreshold,
                  current.bytesReceived < 4 * 1024 * 1024,
                  UIApplication.shared.applicationState == .active
            else { return }   // single stream continues, background-safe
            // Switch to segments: cancel the single task (its
            // cancelled-error is ignored; a late finish is discarded
            // via `upgrading`), create ALL segment tasks now, still
            // in the foreground, so none is discretionary-throttled.
            self.upgrading.insert(id)
            let ids = self.inflight.filter { $0.value.itemID == id }.map { $0.key }
            for taskID in ids { self.inflight[taskID] = nil }
            self.session.getAllTasks { tasks in
                for task in tasks where ids.contains(task.taskIdentifier) {
                    task.cancel()
                }
            }
            self.makeSegments(id, total: probe.total)
            self.persist()
            self.startMissingSegments(id)
            self.upgrading.remove(id)
        }
    }

    private struct Probe {
        var total: Int64
        var acceptsRanges: Bool
        var name: String?
        var etag: String?
    }

    private nonisolated static func probe(item: DownloadItem) async -> Probe? {
        guard let url = URL(string: item.urlString) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var head = URLRequest(url: url, timeoutInterval: 12)
        head.httpMethod = "HEAD"
        for (key, value) in item.headers { head.setValue(value, forHTTPHeaderField: key) }
        var total: Int64 = -1
        var ranges = false
        var name: String?
        var etag: String?
        if let (_, response) = try? await session.data(for: head),
           let http = response as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            total = http.expectedContentLength
            ranges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                .lowercased().contains("bytes")
            name = http.suggestedFilename
            etag = TransferSupport.strongETag(http.value(forHTTPHeaderField: "ETag"))
        }
        // Some hosts omit Accept-Ranges on HEAD but still honour Range.
        // A 1-byte GET is the proof; never download the body.
        if !ranges || total <= 0 {
            var ranged = URLRequest(url: url, timeoutInterval: 12)
            ranged.httpMethod = "GET"
            ranged.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            ranged.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            for (key, value) in item.headers {
                ranged.setValue(value, forHTTPHeaderField: key)
            }
            if let (_, response) = try? await session.data(for: ranged),
               let http = response as? HTTPURLResponse {
                if http.statusCode == 206 {
                    ranges = true
                    if let parsed = TransferSupport.parseContentRange(
                        http.value(forHTTPHeaderField: "Content-Range")),
                       let rangedTotal = parsed.total, rangedTotal > 0 {
                        total = rangedTotal
                    }
                }
                if name == nil { name = http.suggestedFilename }
                if etag == nil {
                    etag = TransferSupport.strongETag(
                        http.value(forHTTPHeaderField: "ETag"))
                }
            }
        }
        guard total > 0 || ranges || name != nil else { return nil }
        return Probe(total: total, acceptsRanges: ranges, name: name, etag: etag)
    }

    private func makeSegments(_ id: UUID, total: Int64) {
        // 32 MiB segments, ALL tasks created upfront in the
        // foreground (connection cap queues the rest inside the
        // daemon, non-discretionary). 32 MiB keeps a retry cheap
        // and wakes the island regularly in the background.
        let segments = TransferSupport.segmentPlan(total: total).map {
            DownloadSegment(start: $0.start, end: $0.end)
        }
        update(id) { $0.segments = segments; $0.bytesReceived = 0 }
    }

    private func request(for item: DownloadItem, range: String? = nil) -> URLRequest? {
        guard let url = URL(string: item.urlString) else { return nil }
        var request = URLRequest(url: url)
        for (key, value) in item.headers { request.setValue(value, forHTTPHeaderField: key) }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        if let etag = item.etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-Range")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private func startSingle(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let task: URLSessionDownloadTask
        if let resume = item.resumeData {
            task = session.downloadTask(withResumeData: resume)
            update(id) { $0.resumeData = nil }
        } else if let request = request(for: item) {
            task = session.downloadTask(with: request)
        } else {
            fail(id, message: "رابط غير صالح", retryable: false)
            return
        }
        task.taskDescription = "\(id.uuidString)|-1"
        task.priority = URLSessionTask.highPriority
        if item.totalBytes > 0 {
            task.countOfBytesClientExpectsToReceive = item.totalBytes
        }
        inflight[task.taskIdentifier] = (id, -1)
        task.resume()
        persist()
    }

    private func startMissingSegments(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        var started = 0
        for (index, segment) in item.segments.enumerated() where !segment.done {
            if inflight.values.contains(where: { $0.itemID == id && $0.segment == index }) {
                continue
            }
            let task: URLSessionDownloadTask
            if let resume = segment.resumeData {
                // Same-point resume for this segment after a drop.
                task = session.downloadTask(withResumeData: resume)
                update(id) { $0.segments[index].resumeData = nil }
            } else if let request = request(
                for: item, range: "bytes=\(segment.start)-\(segment.end)") {
                task = session.downloadTask(with: request)
            } else { continue }
            task.taskDescription = "\(id.uuidString)|\(index)"
            task.priority = URLSessionTask.highPriority
            task.countOfBytesClientExpectsToReceive = segment.length
            inflight[task.taskIdentifier] = (id, index)
            task.resume()
            started += 1
        }
        if started == 0,
           !inflight.values.contains(where: { $0.itemID == id }),
           item.segments.allSatisfy({ $0.done }), !item.segments.isEmpty {
            assemble(id)
        }
    }

    // MARK: - Completion

    private func assemble(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        guard !item.segments.isEmpty, item.segments.allSatisfy({ $0.done }) else { return }
        guard assembling.insert(id).inserted else { return }
        beginAssembleAssertion()
        let destination = uniqueFileURL(name: item.name)
        let parts = partsDirectory(for: id)
        let segments = item.segments
        let expected = item.totalBytes
        // Multi-GB concatenation must not sit on the main actor, and
        // a background relaunch needs an assertion or iOS suspends
        // us mid-copy.
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Self.concatenate(segments: segments, parts: parts,
                                          destination: destination,
                                          expected: expected)
            await MainActor.run {
                guard let self else { return }
                self.assembling.remove(id)
                self.endAssembleAssertion()
                switch result {
                case .success(let size):
                    try? FileManager.default.removeItem(at: parts)
                    self.finish(id, fileName: destination.lastPathComponent, size: size)
                case .failure:
                    try? FileManager.default.removeItem(at: destination)
                    self.update(id) { $0.segments = $0.segments.map {
                        var s = $0; s.done = false; s.received = 0; return s } }
                    self.fail(id, message: "تعذّر تجميع الملف", retryable: true)
                }
            }
        }
    }

    private func beginAssembleAssertion() {
        guard assembleAssertion == .invalid else { return }
        assembleAssertion = UIApplication.shared.beginBackgroundTask(
            withName: "rafidrive-assemble") { [weak self] in
            Task { @MainActor in self?.endAssembleAssertion() }
        }
    }

    private func endAssembleAssertion() {
        guard assembleAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(assembleAssertion)
        assembleAssertion = .invalid
    }

    private enum AssembleError: Error { case sizeMismatch, io }

    nonisolated private static func concatenate(
        segments: [DownloadSegment], parts: URL, destination: URL, expected: Int64
    ) -> Result<Int64, Error> {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        do {
            let writer = try FileHandle(forWritingTo: destination)
            defer { try? writer.close() }
            try writer.truncate(atOffset: 0)
            for (index, segment) in segments.enumerated() {
                let part = parts.appendingPathComponent("\(index).part")
                let partSize = fileLength(part)
                guard partSize == segment.length else {
                    throw AssembleError.sizeMismatch
                }
                let reader = try FileHandle(forReadingFrom: part)
                while let chunk = try reader.read(upToCount: 8 * 1024 * 1024),
                      !chunk.isEmpty {
                    try writer.write(contentsOf: chunk)
                }
                try? reader.close()
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return .failure(error)
        }
        let size = fileLength(destination)
        if expected > 0, size != expected {
            try? FileManager.default.removeItem(at: destination)
            return .failure(AssembleError.sizeMismatch)
        }
        return .success(size)
    }

    nonisolated static func fileLength(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? -1
    }

    private func finish(_ id: UUID, fileName: String, size: Int64) {
        update(id) {
            $0.state = .done
            $0.localFileName = fileName
            if size > 0 { $0.totalBytes = size; $0.bytesReceived = size }
            $0.errorMessage = nil
            $0.resumeData = nil
        }
        speeds[id] = nil
        speedSamples[id] = nil
        completionTick += 1
        persist()
        refreshLiveActivity(force: true)
        if let item = items.first(where: { $0.id == id }) {
            notify(title: "اكتمل التنزيل", body: item.name)
            if let url = item.localURL {
                Task.detached(priority: .utility) { [weak self] in
                    let hash = Self.sha256(of: url)
                    await MainActor.run {
                        self?.update(id) { $0.sha256 = hash }
                        self?.persist()
                    }
                }
            }
        }
    }

    /// Errors that mean "the network went away", not "this file is
    /// broken": they never burn the retry budget and never mark the
    /// item failed — it waits, then resumes from the same byte when
    /// connectivity returns (path monitor wakes it instantly; the
    /// gentle timer below is only a safety net).
    private nonisolated static func isNetworkError(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff]
            .contains(code)
    }

    /// Retry WITHOUT in-process timers: the replacement task is
    /// created immediately and the daemon schedules it via
    /// earliestBeginDate while the app is suspended. (Task.sleep
    /// backoff froze on suspension — one segment error stalled the
    /// whole download until Rafi reopened the app.)
    private func fail(_ id: UUID, message: String, retryable: Bool,
                      network: Bool = false, segment: Int = -1,
                      resume: Data? = nil) {
        guard let item = items.first(where: { $0.id == id }),
              item.state != .done, item.state != .paused else { return }
        if retryable, network || item.retryCount < 8 {
            let attempt = item.retryCount + 1
            let delay = network
                ? min(60.0, 15.0 * pow(2.0, Double(min(attempt, 3) - 1)))
                : min(60.0, pow(2.0, Double(attempt))) + Double.random(in: 0...1)
            update(id) {
                $0.state = .downloading
                $0.retryCount = attempt
                $0.errorMessage = network ? "ينتظر رجوع النت…" : message
                if let resume {
                    if segment >= 0, $0.segments.indices.contains(segment) {
                        $0.segments[segment].resumeData = resume
                    } else if segment == -1 {
                        $0.resumeData = resume
                    }
                }
            }
            persist()
            refreshLiveActivity(force: true)
            restart(id, segment: segment, after: delay)
            return
        }
        let ids = inflight.filter { $0.value.itemID == id }.map { $0.key }
        session.getAllTasks { tasks in
            for task in tasks where ids.contains(task.taskIdentifier) { task.cancel() }
        }
        for taskID in ids {
            inflight[taskID] = nil
            inflightWritten[taskID] = nil
        }
        update(id) { $0.state = .failed; $0.errorMessage = message }
        speeds[id] = nil
        persist()
        refreshLiveActivity(force: true)
        notify(title: "فشل التنزيل", body: item.name)
    }

    /// Recreate one task (segment or single) with daemon-side
    /// backoff. Other segments keep flying untouched.
    private func restart(_ id: UUID, segment: Int, after delay: TimeInterval) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .downloading else { return }
        if segment >= 0 {
            guard item.segments.indices.contains(segment),
                  !item.segments[segment].done,
                  !inflight.values.contains(
                    where: { $0.itemID == id && $0.segment == segment })
            else { return }
            let seg = item.segments[segment]
            let task: URLSessionDownloadTask
            if let resume = seg.resumeData {
                task = session.downloadTask(withResumeData: resume)
                update(id) { $0.segments[segment].resumeData = nil }
            } else if let request = request(
                for: item, range: "bytes=\(seg.start)-\(seg.end)") {
                task = session.downloadTask(with: request)
            } else { return }
            task.taskDescription = "\(id.uuidString)|\(segment)"
            task.priority = URLSessionTask.highPriority
            task.earliestBeginDate = Date().addingTimeInterval(delay)
            task.countOfBytesClientExpectsToReceive = seg.length
            inflight[task.taskIdentifier] = (id, segment)
            task.resume()
        } else if item.isSegmented {
            // Whole-item retry on a segmented file: restart only
            // the missing segments, finished ones stay on disk.
            startMissingSegments(id)
        } else {
            guard !inflight.values.contains(where: { $0.itemID == id })
            else { return }
            let task: URLSessionDownloadTask
            if let resume = item.resumeData {
                task = session.downloadTask(withResumeData: resume)
                update(id) { $0.resumeData = nil }
            } else if let request = request(for: item) {
                task = session.downloadTask(with: request)
            } else { return }
            task.taskDescription = "\(id.uuidString)|-1"
            task.priority = URLSessionTask.highPriority
            task.earliestBeginDate = Date().addingTimeInterval(delay)
            if item.totalBytes > 0 {
                task.countOfBytesClientExpectsToReceive = item.totalBytes
            }
            inflight[task.taskIdentifier] = (id, -1)
            task.resume()
        }
        persist()
    }

    /// Connectivity is back: restart everything waiting on it, now.
    /// Items resume from resumeData / finished segments, so no byte
    /// already fetched is fetched again (segment partials included).
    private func resumeWaitingForNetwork() {
        for item in items where item.state == .queued {
            update(item.id) { $0.retryCount = 0 }
            start(item.id)
        }
    }

    // MARK: - Live Activity (Dynamic Island) — deliberately light
    //
    // Rafi's condition: no weakening the phone, no heat. So updates
    // are throttled hard: at most one every 5 seconds AND only when
    // the whole-percent actually changed. No timers, no polling —
    // piggybacks on progress callbacks that already exist (already
    // throttled to 4 Hz for the UI). ActivityKit itself is rendered
    // by the system, not by our process.

    private func activityState() -> DownloadActivityAttributes.ContentState {
        let active = items.filter { $0.state == .downloading || $0.state == .queued }
        let current = active.first
        let received = active.reduce(Int64(0)) { $0 + $1.bytesReceived }
        let total = active.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let speed = active.reduce(0.0) { $0 + (speeds[$1.id] ?? 0) }
        return DownloadActivityAttributes.ContentState(
            progress: total > 0 ? min(1, Double(received) / Double(total)) : 0,
            currentName: current?.name ?? "",
            activeCount: active.count,
            bytesText: total > 0
                ? "\(ByteFormat.string(received)) / \(ByteFormat.string(total))"
                : ByteFormat.string(received),
            speedText: speed > 1024 ? "\(ByteFormat.string(Int64(speed)))/ث" : "",
            waitingForNetwork: current?.errorMessage == "ينتظر رجوع النت…")
    }

    /// Dismiss every download Live Activity when nothing is queued
    /// or in flight. Adopt leftovers only while a transfer is live.
    func reconcileLiveActivity() {
        if activeCount > 0 {
            startLiveActivityIfNeeded()
            refreshLiveActivity(force: true)
        } else {
            endDownloadActivities()
        }
    }

    private func endDownloadActivities() {
        let activities = Activity<DownloadActivityAttributes>.activities
        liveActivity = nil
        lastActivityPercent = -1
        guard !activities.isEmpty else { return }
        let content = ActivityContent(state: activityState(), staleDate: Date())
        Task { @MainActor in
            guard self.activeCount == 0 else {
                self.reconcileLiveActivity()
                return
            }
            for activity in activities {
                await activity.end(content, dismissalPolicy: .immediate)
            }
            for activity in Activity<DownloadActivityAttributes>.activities
            where self.activeCount == 0 {
                await activity.end(content, dismissalPolicy: .immediate)
            }
        }
    }

    private func startLiveActivityIfNeeded() {
        guard activeCount > 0,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if liveActivity == nil,
           let existing = Activity<DownloadActivityAttributes>.activities.first {
            liveActivity = existing
        }
        if liveActivity != nil {
            refreshLiveActivity(force: true)
            return
        }
        // Starting requires foreground (same rule as uploads).
        guard UIApplication.shared.applicationState == .active else { return }
        let content = ActivityContent(state: activityState(),
                                      staleDate: Date().addingTimeInterval(900))
        liveActivity = try? Activity.request(
            attributes: DownloadActivityAttributes(), content: content,
            pushType: nil)
        lastActivityUpdate = Date()
        lastActivityPercent = Int(activityState().progress * 100)
    }

    private func refreshLiveActivity(force: Bool = false) {
        if liveActivity == nil {
            liveActivity = Activity<DownloadActivityAttributes>.activities.first
        }
        if activeCount == 0 {
            endDownloadActivities()
            return
        }
        guard let activity = liveActivity else {
            startLiveActivityIfNeeded()
            return
        }
        let state = activityState()
        let percent = Int(state.progress * 100)
        // Force (segment finish / error / entering background /
        // completion) still respects a 4s floor so the island
        // never churns or heats the phone; normal progress ticks
        // need a percent change + 5s. Background wakes come from
        // 64 MiB segment finishes, so the island stays live
        // without the app running. (Per-second ticking while
        // suspended would need APNs push updates — no server /
        // push entitlement on free signing, so segment-finish
        // updates are the honest maximum.)
        guard Date().timeIntervalSince(lastActivityUpdate) >= (force ? 4 : 5),
              force || percent != lastActivityPercent
        else { return }
        lastActivityUpdate = Date()
        lastActivityPercent = percent
        let content = ActivityContent(
            state: state, staleDate: Date().addingTimeInterval(900))
        Task { await activity.update(content) }
    }

    /// Streaming SHA-256 (flat memory even for multi-GB files) so
    /// Rafi can verify a download against a published checksum.
    nonisolated static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 4 * 1024 * 1024),
              !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Helpers

    private func uniqueFileURL(name: String) -> URL {
        let clean = Self.sanitized(name)
        var candidate = Self.filesDirectory.appendingPathComponent(clean)
        var counter = 2
        let base = (clean as NSString).deletingPathExtension
        let ext = (clean as NSString).pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            let renamed = ext.isEmpty ? "\(base) (\(counter))"
                                      : "\(base) (\(counter)).\(ext)"
            candidate = Self.filesDirectory.appendingPathComponent(renamed)
            counter += 1
        }
        return candidate
    }

    nonisolated static func sanitized(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // `.` / `..` survive the character filter and would walk
        // out of Downloads/files via appendingPathComponent.
        if cleaned.isEmpty || cleaned == "." || cleaned == ".."
            || cleaned.allSatisfy({ $0 == "." }) {
            return "ملف"
        }
        return String(cleaned.prefix(180))
    }

    nonisolated static func httpFailureLine(_ status: Int) -> String {
        switch status {
        case 401, 403: return "الخادم رفض التنزيل"
        case 404: return "الملف غير موجود على الرابط"
        case 408, 504: return "طوّل الرد، حاول ثانية"
        case 429: return "الخادم مشغول، حاول بعد شوية"
        case 500...599: return "الخادم ما رد صح، حاول بعد شوية"
        default: return "تعذّر التنزيل، حاول ثانية"
        }
    }

    nonisolated static func fileName(from url: URL) -> String {
        let last = url.lastPathComponent.removingPercentEncoding
            ?? url.lastPathComponent
        if !last.isEmpty, last != "/" { return sanitized(last) }
        return sanitized(url.host ?? "ملف")
    }

    private func update(_ id: UUID, _ mutate: (inout DownloadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: storeURL, options: [
            .atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func load() -> [DownloadItem] {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data)
        else { return [] }
        return decoded
    }

    /// Re-attach to tasks the daemon kept running while we were dead;
    /// anything marked downloading with no live task restarts (its
    /// finished segments / resumeData make that cheap).
    private func reattach() {
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else { return }
                var live: Set<UUID> = []
                for task in tasks {
                    guard let parsed = Self.parse(task.taskDescription) else { continue }
                    self.inflight[task.taskIdentifier] = parsed
                    live.insert(parsed.itemID)
                    self.update(parsed.itemID) { $0.state = .downloading }
                }
                for item in self.items
                where (item.state == .downloading || item.state == .queued)
                    && !live.contains(item.id) {
                    self.update(item.id) { $0.state = .queued }
                    self.start(item.id)
                }
                self.persist()
                self.reconcileLiveActivity()
            }
        }
    }

    private nonisolated static func parse(_ description: String?)
        -> (itemID: UUID, segment: Int)? {
        guard let description else { return nil }
        let parts = description.split(separator: "|")
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              let segment = Int(parts[1]) else { return nil }
        return (id, segment)
    }

    private func sampleSpeed(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let now = Date()
        guard let last = speedSamples[id] else {
            speedSamples[id] = (item.bytesReceived, now)
            return
        }
        let dt = now.timeIntervalSince(last.date)
        guard dt >= 0.4 else { return }
        speedSamples[id] = (item.bytesReceived, now)
        let delta = item.bytesReceived - last.bytes
        guard delta >= 0 else { speeds[id] = nil; return }
        let instant = Double(delta) / dt
        speeds[id] = (speeds[id] ?? instant) * 0.6 + instant * 0.4
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "rafidrive-download-\(UUID().uuidString)",
            content: content, trigger: nil))
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadEngine: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let parsed = Self.parse(downloadTask.taskDescription) else { return }
        let written = totalBytesWritten
        let expected = totalBytesExpectedToWrite
        Task { @MainActor in
            self.inflightWritten[downloadTask.taskIdentifier] = written
            if parsed.segment < 0, expected > 0 {
                self.update(parsed.itemID) { $0.totalBytes = expected }
            }
            let now = Date()
            guard now.timeIntervalSince(self.lastProgressPublish) > 0.25 else { return }
            self.lastProgressPublish = now
            self.publishDownloadProgress()
            self.refreshLiveActivity()
        }
    }

    /// Recompute every downloading item from live task bytes so a
    /// global 4 Hz throttle cannot freeze the other rows.
    private func publishDownloadProgress() {
        var writtenByItem: [UUID: [Int: Int64]] = [:]
        for (taskID, written) in inflightWritten {
            guard let meta = inflight[taskID] else { continue }
            writtenByItem[meta.itemID, default: [:]][meta.segment] = written
        }
        for (itemID, segments) in writtenByItem {
            update(itemID) { item in
                if item.isSegmented {
                    for (index, written) in segments
                    where item.segments.indices.contains(index) {
                        item.segments[index].received =
                            min(written, item.segments[index].length)
                    }
                    item.bytesReceived = item.segments.reduce(0) {
                        $0 + ($1.done ? $1.length : $1.received)
                    }
                } else if let written = segments[-1] {
                    item.bytesReceived = written
                }
            }
            sampleSpeed(itemID)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let parsed = Self.parse(downloadTask.taskDescription) else { return }
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        // The temp file dies when this method returns: move it NOW,
        // synchronously, before hopping to the main actor.
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-\(UUID().uuidString).tmp")
        let moved = (try? FileManager.default.moveItem(at: location, to: staging)) != nil
        let suggested = http?.suggestedFilename
        Task { @MainActor in
            self.pendingDelegateWork += 1
            defer { self.pendingDelegateWork -= 1 }
            self.inflight[downloadTask.taskIdentifier] = nil
            self.inflightWritten[downloadTask.taskIdentifier] = nil
            if parsed.segment == -1, self.upgrading.contains(parsed.itemID) {
                // Single stream superseded by segments mid-flight.
                try? FileManager.default.removeItem(at: staging)
                return
            }
            guard moved else {
                self.fail(parsed.itemID, message: "تعذّر حفظ الملف",
                          retryable: true, segment: parsed.segment)
                return
            }
            guard (200..<300).contains(status) else {
                try? FileManager.default.removeItem(at: staging)
                self.fail(parsed.itemID,
                          message: Self.httpFailureLine(status),
                          retryable: status >= 500 || status == 429,
                          segment: parsed.segment)
                return
            }
            guard let item = self.items.first(where: { $0.id == parsed.itemID })
            else {
                try? FileManager.default.removeItem(at: staging)
                return
            }
            if parsed.segment >= 0 {
                // A 200 here means the server ignored Range: this
                // "segment" is the whole file. Abort segmentation
                // and keep it as the finished single-stream result.
                if status == 200 {
                    let ids = self.inflight.filter { $0.value.itemID == parsed.itemID }
                        .map { $0.key }
                    for taskID in ids { self.inflightWritten[taskID] = nil }
                    self.session.getAllTasks { tasks in
                        for task in tasks where ids.contains(task.taskIdentifier) {
                            task.cancel()
                        }
                    }
                    for taskID in ids { self.inflight[taskID] = nil }
                    try? FileManager.default.removeItem(
                        at: self.partsDirectory(for: parsed.itemID))
                    self.update(parsed.itemID) { $0.segments = [] }
                    self.completeSingle(parsed.itemID, staging: staging,
                                        suggested: suggested)
                    return
                }
                guard status == 206,
                      parsed.segment < item.segments.count,
                      TransferSupport.rangeMatches(
                        header: http?.value(forHTTPHeaderField: "Content-Range"),
                        start: item.segments[parsed.segment].start,
                        end: item.segments[parsed.segment].end),
                      Self.fileLength(staging) == item.segments[parsed.segment].length
                else {
                    try? FileManager.default.removeItem(at: staging)
                    self.fail(parsed.itemID, message: "جزء التنزيل غير مطابق",
                              retryable: true, segment: parsed.segment)
                    return
                }
                if let etag = item.etag,
                   let got = TransferSupport.strongETag(
                    http?.value(forHTTPHeaderField: "ETag")),
                   got != etag {
                    try? FileManager.default.removeItem(at: staging)
                    self.update(parsed.itemID) {
                        $0.segments = []
                        $0.etag = nil
                    }
                    self.startSingle(parsed.itemID)
                    return
                }
                let part = self.partsDirectory(for: parsed.itemID)
                    .appendingPathComponent("\(parsed.segment).part")
                try? FileManager.default.removeItem(at: part)
                do {
                    try FileManager.default.moveItem(at: staging, to: part)
                } catch {
                    self.fail(parsed.itemID, message: "تعذّر حفظ جزء",
                              retryable: true, segment: parsed.segment)
                    return
                }
                self.update(parsed.itemID) { item in
                    if item.segments.indices.contains(parsed.segment) {
                        item.segments[parsed.segment].done = true
                        item.segments[parsed.segment].received =
                            item.segments[parsed.segment].length
                    }
                    item.bytesReceived = item.segments.reduce(0) {
                        $0 + ($1.done ? $1.length : $1.received)
                    }
                }
                self.sampleSpeed(parsed.itemID)
                self.persist()
                // Background wake: keep the island truthful.
                self.refreshLiveActivity(force: true)
                if let fresh = self.items.first(where: { $0.id == parsed.itemID }),
                   fresh.segments.allSatisfy({ $0.done }) {
                    self.assemble(parsed.itemID)
                }
            } else {
                _ = item
                self.completeSingle(parsed.itemID, staging: staging,
                                    suggested: suggested)
            }
        }
    }

    private func completeSingle(_ id: UUID, staging: URL, suggested: String?) {
        if let suggested, !suggested.isEmpty,
           items.first(where: { $0.id == id })?.name.contains(".") == false {
            update(id) { $0.name = Self.sanitized(suggested) }
        }
        guard let item = items.first(where: { $0.id == id }) else {
            try? FileManager.default.removeItem(at: staging)
            return
        }
        let destination = uniqueFileURL(name: item.name)
        do {
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            fail(id, message: "تعذّر حفظ الملف", retryable: true)
            return
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path)[.size] as? Int64) ?? nil
        finish(id, fileName: destination.lastPathComponent, size: size ?? -1)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error, let parsed = Self.parse(task.taskDescription) else { return }
        let nsError = error as NSError
        let resume = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Task { @MainActor in
            self.pendingDelegateWork += 1
            defer { self.pendingDelegateWork -= 1 }
            self.inflight[task.taskIdentifier] = nil
            self.inflightWritten[task.taskIdentifier] = nil
            guard let item = self.items.first(where: { $0.id == parsed.itemID }),
                  item.state == .downloading else { return }
            if nsError.code == NSURLErrorCancelled {
                return   // pause/cancel/upgrade already handled
            }
            self.fail(parsed.itemID,
                      message: APIClient.friendly(error), retryable: true,
                      network: Self.isNetworkError(error),
                      segment: parsed.segment, resume: resume)
        }
    }

    nonisolated func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            // Do not release the system handler until delegate
            // commits (file moves, retries, assembly, island)
            // finish — releasing early suspends us mid-commit.
            // Bounded so we never watchdog ourselves.
            let deadline = Date().addingTimeInterval(25)
            while self.pendingDelegateWork > 0, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}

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
/// - Resume: single-stream via resumeData; segmented via finished
///   segment files on disk (a paused segment restarts, max ~16 MiB
///   re-fetched). Retry with exponential backoff per segment/file.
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
    private var speedSamples: [UUID: (bytes: Int64, date: Date)] = [:]
    private var lastProgressPublish = Date.distantPast
    private var probing: Set<UUID> = []
    /// Bumped whenever a waiting item is woken early (network back),
    /// so stale backoff timers become no-ops instead of double-starts.
    private var wakeGeneration: [UUID: Int] = [:]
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
        config.waitsForConnectivity = true
        // 6 parallel segment connections per host (browser-class).
        // HTTP/2 hosts multiplex them; HTTP/1.1 hosts get real
        // parallel connections, which is the point vs throttling.
        config.httpMaximumConnectionsPerHost = 6
        config.multipathServiceType = .handover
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
        reattach()
        drainSharedURLs()
    }

    // MARK: - Public API

    @discardableResult
    func enqueue(url: URL, suggestedName: String? = nil,
                 headers: [String: String] = [:]) -> UUID {
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.fileName(from: url)
        var item = DownloadItem(urlString: url.absoluteString, name: name)
        item.headers = headers
        items.insert(item, at: 0)
        persist()
        requestNotificationPermission()
        start(item.id)
        return item.id
    }

    func pause(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .downloading || item.state == .queued else { return }
        update(id) { $0.state = .paused; $0.errorMessage = nil }
        speeds[id] = nil
        speedSamples[id] = nil
        let ids = inflight.filter { $0.value.itemID == id }.map { $0.key }
        session.getAllTasks { [weak self] tasks in
            for task in tasks where ids.contains(task.taskIdentifier) {
                if let download = task as? URLSessionDownloadTask,
                   self?.inflight[task.taskIdentifier]?.segment == -1 {
                    // Single-stream: keep resumeData for a true resume.
                    download.cancel(byProducingResumeData: { data in
                        Task { @MainActor in
                            self?.update(id) { $0.resumeData = data }
                            self?.persist()
                        }
                    })
                } else {
                    // Segment: finished segments stay on disk; this
                    // one restarts on resume (bounded re-fetch).
                    task.cancel()
                }
            }
        }
        for taskID in ids { inflight[taskID] = nil }
        persist()
        refreshLiveActivity(force: true)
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
        for taskID in ids { inflight[taskID] = nil }
        if let item = items.first(where: { $0.id == id }), let url = item.localURL {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: partsDirectory(for: id))
        items.removeAll { $0.id == id }
        speeds[id] = nil
        persist()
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
              // Segmented items may legitimately have other segments
              // still flying when a retry fires; startMissingSegments
              // dedupes. Single-stream must not double-start.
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
        if item.resumeData != nil {
            startSingle(id)   // resume blob already knows its ranges
            return
        }
        // Probe first (foreground, seconds): size + Range support
        // decide segmented vs single. A failed probe never blocks
        // the download — it just means single-stream.
        probing.insert(id)
        Task { [weak self] in
            let probe = await Self.probe(item: item)
            guard let self else { return }
            self.probing.remove(id)
            guard self.items.first(where: { $0.id == id })?.state == .downloading
            else { return }   // paused/cancelled while probing
            if let probe {
                self.update(id) {
                    if probe.total > 0 { $0.totalBytes = probe.total }
                    if let name = probe.name, !$0.name.contains(".") {
                        $0.name = name
                    }
                }
                if probe.acceptsRanges, probe.total >= 16 * 1024 * 1024 {
                    self.makeSegments(id, total: probe.total)
                    self.persist()
                    self.startMissingSegments(id)
                    return
                }
            }
            self.persist()
            self.startSingle(id)
        }
    }

    private struct Probe { var total: Int64; var acceptsRanges: Bool; var name: String? }

    private nonisolated static func probe(item: DownloadItem) async -> Probe? {
        guard let url = URL(string: item.urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "HEAD"
        for (key, value) in item.headers { request.setValue(value, forHTTPHeaderField: key) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode) else { return nil }
        let ranges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
            .lowercased().contains("bytes")
        return Probe(total: http.expectedContentLength,
                     acceptsRanges: ranges,
                     name: http.suggestedFilename)
    }

    private func makeSegments(_ id: UUID, total: Int64) {
        // ~8-16 MiB per segment, at most 6 in parallel: enough to
        // beat per-connection throttles without hammering the host
        // or fragmenting small files.
        let target: Int64 = 12 * 1024 * 1024
        let count = max(2, min(6, Int((total + target - 1) / target)))
        let size = (total + Int64(count) - 1) / Int64(count)
        var segments: [DownloadSegment] = []
        var start: Int64 = 0
        while start < total {
            let end = min(total - 1, start + size - 1)
            segments.append(DownloadSegment(start: start, end: end))
            start = end + 1
        }
        update(id) { $0.segments = segments; $0.bytesReceived = 0 }
    }

    private func request(for item: DownloadItem, range: String? = nil) -> URLRequest? {
        guard let url = URL(string: item.urlString) else { return nil }
        var request = URLRequest(url: url)
        for (key, value) in item.headers { request.setValue(value, forHTTPHeaderField: key) }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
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
        let destination = uniqueFileURL(name: item.name)
        let parts = partsDirectory(for: id)
        // Streaming concatenation; runs in the background-relaunch
        // window, so keep it plain file IO, no parsing.
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        do {
            let writer = try FileHandle(forWritingTo: destination)
            defer { try? writer.close() }
            for index in item.segments.indices {
                let part = parts.appendingPathComponent("\(index).part")
                let reader = try FileHandle(forReadingFrom: part)
                while let chunk = try reader.read(upToCount: 4 * 1024 * 1024),
                      !chunk.isEmpty {
                    try writer.write(contentsOf: chunk)
                }
                try? reader.close()
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            fail(id, message: "تعذّر تجميع الملف", retryable: true)
            return
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path)[.size] as? Int64) ?? nil
        if item.totalBytes > 0, let size, size != item.totalBytes {
            try? FileManager.default.removeItem(at: destination)
            update(id) { $0.segments = $0.segments.map {
                var s = $0; s.done = false; s.received = 0; return s } }
            fail(id, message: "حجم الملف غير مكتمل، إعادة محاولة", retryable: true)
            return
        }
        try? FileManager.default.removeItem(at: parts)
        finish(id, fileName: destination.lastPathComponent,
               size: size ?? item.totalBytes)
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

    private func fail(_ id: UUID, message: String, retryable: Bool,
                      network: Bool = false) {
        guard let item = items.first(where: { $0.id == id }),
              item.state != .done, item.state != .paused else { return }
        let ids = inflight.filter { $0.value.itemID == id }.map { $0.key }
        if network {
            // Quiet wait: 15s → 30s → 60s cap, no CPU loop, and the
            // path monitor usually wakes it long before the timer.
            let attempt = item.retryCount + 1
            let delay = min(60.0, 15.0 * pow(2.0, Double(min(attempt, 3) - 1)))
            update(id) {
                $0.state = .queued
                $0.retryCount = attempt
                $0.errorMessage = "ينتظر رجوع النت…"
            }
            speeds[id] = nil
            persist()
            refreshLiveActivity(force: true)
            scheduleWake(id, after: delay)
        } else if retryable, item.retryCount < 8 {
            let attempt = item.retryCount + 1
            let delay = min(60.0, pow(2.0, Double(attempt))) + Double.random(in: 0...1)
            update(id) {
                $0.state = .queued
                $0.retryCount = attempt
                $0.errorMessage = message
            }
            speeds[id] = nil
            persist()
            scheduleWake(id, after: delay)
        } else {
            session.getAllTasks { tasks in
                for task in tasks where ids.contains(task.taskIdentifier) { task.cancel() }
            }
            for taskID in ids { inflight[taskID] = nil }
            update(id) { $0.state = .failed; $0.errorMessage = message }
            speeds[id] = nil
            persist()
            notify(title: "فشل التنزيل", body: item.name)
        }
    }

    private func scheduleWake(_ id: UUID, after delay: TimeInterval) {
        let generation = (wakeGeneration[id] ?? 0) + 1
        wakeGeneration[id] = generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.wakeGeneration[id] == generation,
                  self.items.first(where: { $0.id == id })?.state == .queued
            else { return }
            self.start(id)
        }
    }

    /// Connectivity is back: restart everything waiting on it, now.
    /// Items resume from resumeData / finished segments, so no byte
    /// already fetched is fetched again (segment partials included).
    private func resumeWaitingForNetwork() {
        for item in items where item.state == .queued {
            wakeGeneration[item.id, default: 0] += 1  // kill stale timers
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

    private func startLiveActivityIfNeeded() {
        guard liveActivity == nil,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let existing = Activity<DownloadActivityAttributes>.activities.first {
            liveActivity = existing
            refreshLiveActivity(force: true)
            return
        }
        // Starting requires foreground (same rule as uploads).
        guard UIApplication.shared.applicationState == .active else { return }
        let content = ActivityContent(state: activityState(),
                                      staleDate: Date().addingTimeInterval(120))
        liveActivity = try? Activity.request(
            attributes: DownloadActivityAttributes(), content: content,
            pushType: nil)
        lastActivityUpdate = Date()
        lastActivityPercent = Int(activityState().progress * 100)
    }

    private func refreshLiveActivity(force: Bool = false) {
        guard let activity = liveActivity else {
            if activeCount > 0 { startLiveActivityIfNeeded() }
            return
        }
        if activeCount == 0 {
            liveActivity = nil
            lastActivityPercent = -1
            let content = ActivityContent(state: activityState(), staleDate: nil)
            Task {
                await activity.end(
                    content,
                    dismissalPolicy: .after(Date().addingTimeInterval(4)))
            }
            return
        }
        let state = activityState()
        let percent = Int(state.progress * 100)
        guard force
            || (percent != lastActivityPercent
                && Date().timeIntervalSince(lastActivityUpdate) >= 5)
        else { return }
        lastActivityUpdate = Date()
        lastActivityPercent = percent
        let content = ActivityContent(
            state: state, staleDate: Date().addingTimeInterval(120))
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
        return cleaned.isEmpty ? "ملف" : String(cleaned.prefix(180))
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
        try? data.write(to: storeURL, options: .atomic)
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
        Task { @MainActor in
            let now = Date()
            guard now.timeIntervalSince(self.lastProgressPublish) > 0.25 else { return }
            self.lastProgressPublish = now
            self.update(parsed.itemID) { item in
                if parsed.segment >= 0, item.segments.indices.contains(parsed.segment) {
                    item.segments[parsed.segment].received =
                        min(totalBytesWritten, item.segments[parsed.segment].length)
                    item.bytesReceived = item.segments.reduce(0) {
                        $0 + ($1.done ? $1.length : $1.received)
                    }
                } else {
                    item.bytesReceived = totalBytesWritten
                    if totalBytesExpectedToWrite > 0 {
                        item.totalBytes = totalBytesExpectedToWrite
                    }
                }
            }
            self.sampleSpeed(parsed.itemID)
            self.refreshLiveActivity()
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
            self.inflight[downloadTask.taskIdentifier] = nil
            guard moved else {
                self.fail(parsed.itemID, message: "تعذّر حفظ الملف", retryable: true)
                return
            }
            guard (200..<300).contains(status) else {
                try? FileManager.default.removeItem(at: staging)
                self.fail(parsed.itemID,
                          message: "الخادم رد \(status)",
                          retryable: status >= 500 || status == 429)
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
                let part = self.partsDirectory(for: parsed.itemID)
                    .appendingPathComponent("\(parsed.segment).part")
                try? FileManager.default.removeItem(at: part)
                do {
                    try FileManager.default.moveItem(at: staging, to: part)
                } catch {
                    self.fail(parsed.itemID, message: "تعذّر حفظ جزء",
                              retryable: true)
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
            self.inflight[task.taskIdentifier] = nil
            guard let item = self.items.first(where: { $0.id == parsed.itemID }),
                  item.state == .downloading else { return }
            if nsError.code == NSURLErrorCancelled {
                return   // pause/cancel already handled by the caller
            }
            if let resume {
                if parsed.segment == -1 {
                    self.update(parsed.itemID) { $0.resumeData = resume }
                } else {
                    self.update(parsed.itemID) { item in
                        if item.segments.indices.contains(parsed.segment) {
                            item.segments[parsed.segment].resumeData = resume
                        }
                    }
                }
            }
            self.fail(parsed.itemID,
                      message: APIClient.friendly(error), retryable: true,
                      network: Self.isNetworkError(error))
        }
    }

    nonisolated func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}

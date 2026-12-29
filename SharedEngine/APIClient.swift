import Foundation
import ImageIO
import UIKit

enum ConnectionKind: String {
    case unknown, lan, tunnel

    var arabicLabel: String {
        switch self {
        case .unknown: return "غير متصل"
        case .lan: return "محلي"
        case .tunnel: return "نفق"
        }
    }
}

enum APIError: LocalizedError {
    case notConfigured
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        // Short Arabic only — the raw server body (HTML included)
        // must never reach the screen.
        switch self {
        case .notConfigured: return "أدخل الرابط والتوكن أولاً"
        case .http(let code, _):
            switch code {
            case 401, 403: return "التوكن مرفوض، تأكد منه بالإعدادات"
            case 404: return "غير موجود على الخادم"
            case 409: return "تعارض على الخادم، حدّث وحاول ثانية"
            case 413: return "الملف أكبر من الحد المسموح"
            case 429: return "الخادم مشغول، حاول بعد شوية"
            case 500...599: return "الخادم ما رد صح، حاول بعد شوية"
            default: return "صار خطأ بالاتصال بالخادم"
            }
        case .badResponse: return "رد غير مفهوم من الخادم"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .http(let code, _): return code == 429 || code >= 500
        case .notConfigured, .badResponse: return false
        }
    }
}

/// Control-plane client (ping / init / status / complete). Data transfer
/// itself goes through the background URLSession in UploadEngine; these
/// small JSON calls use a short-lived foreground session.
enum APIClient {
    /// One persistent foreground session for everything interactive
    /// (gallery JSON, thumbs, full photos, downloads): connections —
    /// and the HTTP/2 connection to the tunnel — stay warm and shared
    /// instead of every screen paying a fresh handshake. 8 connections
    /// per host keeps a thumb grid fed over plain HTTP/1.1 on the LAN;
    /// over HTTPS URLSession multiplexes HTTP/2 streams itself.
    private static let redirectGuard = TokenRedirectGuard()
    private static let controlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 8
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        // X-App-Token must never follow a 307 to another host.
        return URLSession(configuration: config,
                          delegate: redirectGuard,
                          delegateQueue: nil)
    }()

    /// Dedicated session for vault file downloads so a large original
    /// does not share the gallery control session's connection budget.
    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.waitsForConnectivity = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = TransferSupport.connectionsPerHost
        config.networkServiceType = .responsiveData
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config,
                          delegate: redirectGuard,
                          delegateQueue: nil)
    }()

    private final class TokenRedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func normalizedBase(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// https anywhere; http only to a private/LAN host. The old
    /// prefix check accepted `http://192.168.evil.com` and rejected
    /// a legitimate `http://10.x` Kali.
    static func isAllowedServerURL(_ raw: String) -> Bool {
        let trimmed = normalizedBase(raw)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return isPrivateHost(host)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        if host.contains(":") {
            return host == "::1" || host.hasPrefix("fe80:")
                || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) })
        else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    // Last resolved route, shared by engine + gallery + trash. Without
    // it every gallery open away from home paid the full LAN ping
    // timeout before loading anything. TTLs: LAN 60s (leaving home is
    // noticed quickly), tunnel 180s (coming home still upgrades to LAN
    // within minutes; the tunnel keeps working meanwhile). Any real
    // request failure invalidates via invalidateResolvedBase().
    private static let resolveLock = NSLock()
    private static var resolvedCache: (base: String, kind: ConnectionKind, date: Date)?

    static func invalidateResolvedBase() {
        resolveLock.lock()
        resolvedCache = nil
        resolveLock.unlock()
    }

    /// Try the LAN address first (1s budget — LAN RTT is milliseconds,
    /// 1s is already generous for a busy Kali); fall back to the tunnel
    /// URL saved in Keychain. Both point at the same Kali server, so an
    /// upload_id created on one route is valid on the other.
    static func resolveBaseURL() async throws -> (base: String, kind: ConnectionKind) {
        guard let tunnel = KeychainStore.serverURL, !tunnel.isEmpty,
              let token = KeychainStore.appToken, !token.isEmpty else {
            throw APIError.notConfigured
        }
        resolveLock.lock()
        let cached = resolvedCache
        resolveLock.unlock()
        if let cached {
            let ttl: TimeInterval = cached.kind == .lan ? 60 : 180
            if Date().timeIntervalSince(cached.date) < ttl {
                return (cached.base, cached.kind)
            }
        }
        let resolved: (base: String, kind: ConnectionKind)
        if await ping(base: SharedConstants.lanBaseURL, token: token, timeout: 1.0) {
            resolved = (SharedConstants.lanBaseURL, .lan)
        } else {
            resolved = (normalizedBase(tunnel), .tunnel)
        }
        resolveLock.lock()
        resolvedCache = (resolved.base, resolved.kind, Date())
        resolveLock.unlock()
        return resolved
    }

    static func ping(base: String, token: String, timeout: TimeInterval) async -> Bool {
        guard let url = URL(string: "\(normalizedBase(base))/api/app/ping") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 1
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }

    // MARK: - Chunked upload contract

    private struct InitRequest: Encodable { let name: String; let folder: String; let size: Int64 }
    private struct InitResponse: Decodable {
        let uploadID: String
        let chunkSize: Int64?
        enum CodingKeys: String, CodingKey {
            case uploadID = "upload_id"
            case chunkSize = "chunk_size"
        }
    }
    private struct CompleteRequest: Encodable { let uploadID: String
        enum CodingKeys: String, CodingKey { case uploadID = "upload_id" } }
    private struct StatusResponse: Decodable {
        let receivedRanges: [[Int64]]
        let size: Int64
        enum CodingKeys: String, CodingKey {
            case receivedRanges = "received_ranges"
            case size
        }
    }

    static func initUpload(base: String, token: String, item: UploadItem) async throws
        -> (uploadID: String, chunkSize: Int64) {
        let body = try JSONEncoder().encode(
            InitRequest(name: item.name, folder: item.folder, size: item.size))
        let data = try await postJSON(base: base, path: "/api/app/upload/init",
                                      token: token, body: body)
        guard let decoded = try? JSONDecoder().decode(InitResponse.self, from: data) else {
            throw APIError.badResponse
        }
        let chunk = decoded.chunkSize.flatMap { $0 > 0 ? $0 : nil }
            ?? SharedConstants.defaultChunkSize
        return (decoded.uploadID, chunk)
    }

    static func status(base: String, token: String, uploadID: String) async throws
        -> (ranges: [[Int64]], size: Int64) {
        var components = URLComponents(string: "\(normalizedBase(base))/api/app/upload/status")
        components?.queryItems = [URLQueryItem(name: "upload_id", value: uploadID)]
        guard let url = components?.url else { throw APIError.badResponse }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        let (data, response) = try await controlSession.data(for: request)
        try validate(response, data: data)
        guard let decoded = try? JSONDecoder().decode(StatusResponse.self, from: data) else {
            throw APIError.badResponse
        }
        return (decoded.receivedRanges, decoded.size)
    }

    private struct CompleteResponse: Decodable {
        let jobID: String?
        enum CodingKeys: String, CodingKey { case jobID = "job_id" }
    }

    /// Accepts the assembled upload and returns the server job id.
    /// A 2xx here only means the job was queued — verification is a
    /// later step (`/api/app/exists` / files list `verified`).
    static func complete(base: String, token: String, uploadID: String) async throws -> String? {
        let body = try JSONEncoder().encode(CompleteRequest(uploadID: uploadID))
        let data = try await postJSON(base: base, path: "/api/app/upload/complete",
                                      token: token, body: body)
        return (try? JSONDecoder().decode(CompleteResponse.self, from: data))?.jobID
    }

    static func jobID(fromOneShotBody data: Data?) -> String? {
        guard let data else { return nil }
        return (try? JSONDecoder().decode(CompleteResponse.self, from: data))?.jobID
    }

    /// Optional server-side dedup probe. Not part of the required contract:
    /// any error / 404 / unexpected body means "unknown, upload it".
    /// If the server implements GET /api/app/exists?hash=&size= returning
    /// {"exists": true}, already-stored content is skipped with no transfer.
    private struct ExistsResponse: Decodable { let exists: Bool }

    static func existsOnServer(base: String, token: String,
                               hash: String, size: Int64) async -> Bool {
        var components = URLComponents(string: "\(normalizedBase(base))/api/app/exists")
        components?.queryItems = [
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "size", value: String(size)),
        ]
        guard let url = components?.url else { return false }
        var request = URLRequest(url: url)
        // Optional probe gating the upload start: 5s is plenty for a
        // LAN/tunnel round trip; slower than that, just upload.
        request.timeoutInterval = 5
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        guard let (data, response) = try? await controlSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(ExistsResponse.self, from: data)
        else { return false }
        return decoded.exists
    }

    /// Vault usage for the home stats card (Immich/Google Photos pattern).
    /// Any failure returns nil and the card simply stays hidden.
    struct ServerStats: Decodable {
        let files: Int
        let bytes: Int64
        let photo: Int?
        let video: Int?
        let file: Int?
        let telegram: Bool?
    }

    static func appStats(base: String, token: String) async -> ServerStats? {
        guard let url = URL(string: "\(normalizedBase(base))/api/app/stats") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        guard let (data, response) = try? await controlSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(ServerStats.self, from: data)
    }

    // MARK: - Gallery (app-token lane)

    struct RemoteFile: Decodable, Identifiable, Hashable {
        let id: Int
        let path: String
        let name: String
        let folder: String
        let size: Int64
        let verified: Bool
        let createdAt: Double
        let kind: String          // photo | video | file
        let w: Int?
        let h: Int?
        let duration: Double?
        let thumb: Bool
        /// GPS from EXIF, extracted server-side at upload. Optional:
        /// absent on old servers and on files with no location.
        let lat: Double?
        let lon: Double?
        enum CodingKeys: String, CodingKey {
            case id, path, name, folder, size, verified, kind, w, h
            case duration, thumb, lat, lon
            case createdAt = "created_at"
        }
        var isPhoto: Bool { kind == "photo" }
        var isVideo: Bool { kind == "video" }
        /// Stable identity for the thumb/original disk caches. Size +
        /// creation time are included so a replaced file (same id,
        /// new content) never serves a stale cached image.
        var cacheKey: String { "\(id)-\(size)-\(Int(createdAt))" }
    }

    private struct FilesResponse: Decodable {
        let files: [RemoteFile]
        let folders: [String]?
    }

    static func fetchFiles(base: String, token: String,
                           filter: String = "all", query: String = "")
        async throws -> (files: [RemoteFile], folders: [String]) {
        var components = URLComponents(string: "\(normalizedBase(base))/api/app/files")
        components?.queryItems = [
            URLQueryItem(name: "filter", value: filter),
            URLQueryItem(name: "q", value: query),
        ]
        guard let url = components?.url else { throw APIError.badResponse }
        let data = try await getData(url: url, token: token)
        guard let decoded = try? JSONDecoder().decode(FilesResponse.self, from: data)
        else { throw APIError.badResponse }
        return (decoded.files, decoded.folders ?? [])
    }

    /// Only files that carry GPS coordinates, for the map tab.
    static func fetchMapFiles(base: String, token: String)
        async throws -> [RemoteFile] {
        guard let url = URL(string: "\(normalizedBase(base))/api/app/map")
        else { throw APIError.badResponse }
        let data = try await getData(url: url, token: token)
        guard let decoded = try? JSONDecoder().decode(FilesResponse.self, from: data)
        else { throw APIError.badResponse }
        return decoded.files.filter { $0.lat != nil && $0.lon != nil }
    }

    static func fetchTrash(base: String, token: String) async throws -> [RemoteFile] {
        guard let url = URL(string: "\(normalizedBase(base))/api/app/trash")
        else { throw APIError.badResponse }
        let data = try await getData(url: url, token: token)
        guard let decoded = try? JSONDecoder().decode(FilesResponse.self, from: data)
        else { throw APIError.badResponse }
        return decoded.files
    }

    static func deleteOrRestore(base: String, token: String,
                                id: Int, restore: Bool) async throws {
        let action = restore ? "restore" : "delete"
        _ = try await postJSON(base: base, path: "/api/app/file/\(id)/\(action)",
                               token: token, body: Data("{}".utf8))
    }

    static func fileURL(base: String, id: Int, what: String) -> URL? {
        URL(string: "\(normalizedBase(base))/api/app/file/\(id)/\(what)")
    }

    /// Thumbnail bytes through the disk cache + in-flight coalescing:
    /// grid, memories strip, detail and on-device AI all share one
    /// fetch per file instead of re-downloading on every appearance.
    static func thumbData(base: String, token: String, id: Int,
                          cacheKey: String? = nil,
                          priority: TaskPriority = .userInitiated) async -> Data? {
        await ThumbCache.shared.data(key: cacheKey ?? "\(id)", priority: priority) {
            guard let url = fileURL(base: base, id: id, what: "thumb") else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue(token, forHTTPHeaderField: "X-App-Token")
            return await fetchData(request, priority: URLSessionTask.defaultPriority)
        }
    }

    /// Decoded, downsampled, display-ready thumbnail. Memory-cache
    /// hits return synchronously via ThumbCache.cachedImage so cells
    /// never flash a placeholder on scroll-back.
    static func thumbImage(base: String, token: String, file: RemoteFile,
                           maxPixel: Int = 384,
                           priority: TaskPriority = .userInitiated) async -> UIImage? {
        await ThumbCache.shared.image(key: file.cacheKey, maxPixel: maxPixel,
                                      priority: priority) {
            await thumbData(base: base, token: token, id: file.id,
                            cacheKey: file.cacheKey, priority: priority)
        }
    }

    /// Warm the thumb cache ahead of the scroll position. Bounded
    /// concurrency, utility priority, already-cached files skipped —
    /// prefetch must never compete with what is on screen.
    static func prefetchThumbs(base: String, token: String,
                               files: [RemoteFile]) {
        let pending = files.filter {
            $0.thumb && ThumbCache.shared.cachedImage(key: $0.cacheKey,
                                                      maxPixel: 384) == nil
        }
        guard !pending.isEmpty else { return }
        Task.detached(priority: .utility) {
            var index = 0
            while index < pending.count {
                let batch = Array(pending[index..<min(index + 6, pending.count)])
                index += batch.count
                await withTaskGroup(of: Void.self) { group in
                    for file in batch {
                        group.addTask {
                            _ = await thumbImage(base: base, token: token,
                                                 file: file, priority: .utility)
                        }
                    }
                }
            }
            ThumbCache.shared.pruneIfNeeded()
        }
    }

    /// Full original bytes for the detail view: disk-cached (reopening
    /// a viewed photo is instant, no re-download), fetched at the
    /// highest task priority on the warm control session so the sharp
    /// image replaces the thumb as fast as the link allows. Photos
    /// over the cache cap still load, they just are not stored.
    static func contentData(base: String, token: String,
                            file: RemoteFile) async -> Data? {
        await OriginalCache.shared.data(key: file.cacheKey,
                                        storeLimit: OriginalCache.maxItemBytes) {
            guard let url = fileURL(base: base, id: file.id, what: "content")
            else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 120
            request.networkServiceType = .responsiveData
            request.setValue(token, forHTTPHeaderField: "X-App-Token")
            return await fetchData(request, priority: URLSessionTask.highPriority)
        }
    }

    /// Prefetch a neighbour's original into the disk cache at low
    /// priority, after the on-screen photo has loaded. Photos only,
    /// size-capped: prefetching a 500MB video would be theft, not help.
    static func prefetchOriginal(base: String, token: String,
                                 file: RemoteFile) {
        guard file.isPhoto, file.size <= OriginalCache.maxItemBytes,
              !OriginalCache.shared.hasCached(key: file.cacheKey) else { return }
        Task.detached(priority: .utility) {
            _ = await OriginalCache.shared.data(
                key: file.cacheKey, storeLimit: OriginalCache.maxItemBytes,
                priority: .utility) {
                guard let url = fileURL(base: base, id: file.id, what: "content")
                else { return nil }
                var request = URLRequest(url: url)
                request.timeoutInterval = 120
                request.networkServiceType = .background
                request.setValue(token, forHTTPHeaderField: "X-App-Token")
                return await fetchData(request, priority: URLSessionTask.lowPriority)
            }
            OriginalCache.shared.pruneIfNeeded()
        }
    }

    /// dataTask with an explicit priority (the async data(for:) API
    /// cannot set one) and real cancellation when the caller goes away.
    private static func fetchData(_ request: URLRequest,
                                  priority: Float) async -> Data? {
        final class TaskBox {
            private let lock = NSLock()
            private var task: URLSessionDataTask?
            func set(_ task: URLSessionDataTask) {
                lock.lock(); self.task = task; lock.unlock()
            }
            func cancel() {
                lock.lock(); let task = self.task; lock.unlock()
                task?.cancel()
            }
        }
        let box = TaskBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = controlSession.dataTask(with: request) { data, response, _ in
                    guard let data,
                          (response as? HTTPURLResponse)?.statusCode == 200
                    else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: data)
                }
                task.priority = priority
                box.set(task)
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Full download to a temp file (for share sheet / save). Large
    /// vault files use parallel Range requests — Kali already serves
    /// 206 + ETag — then assemble with a size check. Small files stay
    /// single-stream. Token never follows a redirect.
    static func downloadFile(base: String, token: String,
                             file: RemoteFile) async throws -> URL {
        guard let url = fileURL(base: base, id: file.id, what: "download")
        else { throw APIError.badResponse }
        let destination = try vaultDownloadDestination(name: file.name)
        if file.size >= TransferSupport.downloadSegmentThreshold {
            do {
                try await downloadRanged(url: url, token: token,
                                         expectedSize: file.size,
                                         destination: destination)
                return destination
            } catch {
                try? FileManager.default.removeItem(at: destination)
                // Range path failed: fall back to one stream rather
                // than failing a share/save the user is waiting on.
            }
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3600
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (tempURL, response) = try await downloadSession.download(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)
        if file.size > 0 {
            let size = (try? FileManager.default.attributesOfItem(
                atPath: destination.path)[.size] as? Int64) ?? -1
            if size != file.size {
                try? FileManager.default.removeItem(at: destination)
                throw APIError.badResponse
            }
        }
        return destination
    }

    private static func vaultDownloadDestination(name: String) throws -> URL {
        // Unique directory per download + leaf name only: a server
        // name containing "../" must not escape the downloads folder
        // (removeItem below would delete whatever it pointed at),
        // and concurrent downloads of same-named files must not
        // delete each other's result before the share sheet reads it.
        let leaf = (name as NSString).lastPathComponent
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rafidrive-downloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        return directory.appendingPathComponent(leaf.isEmpty ? "file" : leaf)
    }

    private static func downloadRanged(url: URL, token: String,
                                       expectedSize: Int64,
                                       destination: URL) async throws {
        var probe = URLRequest(url: url, timeoutInterval: 20)
        probe.httpMethod = "HEAD"
        probe.setValue(token, forHTTPHeaderField: "X-App-Token")
        let (_, probeResponse) = try await downloadSession.data(for: probe)
        guard let http = probeResponse as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw APIError.http((probeResponse as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        let total = http.expectedContentLength > 0
            ? http.expectedContentLength : expectedSize
        let rangesOK = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
            .lowercased().contains("bytes")
        guard total >= TransferSupport.downloadSegmentThreshold, rangesOK else {
            throw APIError.badResponse
        }
        let etag = TransferSupport.strongETag(http.value(forHTTPHeaderField: "ETag"))
        let plan = TransferSupport.segmentPlan(total: total)
        let partsDir = destination.deletingLastPathComponent()
            .appendingPathComponent("parts", isDirectory: true)
        try FileManager.default.createDirectory(at: partsDir,
                                                withIntermediateDirectories: true)
        try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            var next = 0
            var inflight = 0
            func enqueue() {
                while inflight < TransferSupport.connectionsPerHost, next < plan.count {
                    let index = next
                    let segment = plan[index]
                    next += 1
                    inflight += 1
                    group.addTask {
                        let part = try await fetchRange(
                            url: url, token: token, etag: etag,
                            start: segment.start, end: segment.end,
                            directory: partsDir, index: index)
                        return (index, part)
                    }
                }
            }
            enqueue()
            var received = 0
            while inflight > 0, let (_, _) = try await group.next() {
                inflight -= 1
                received += 1
                enqueue()
            }
            guard received == plan.count else { throw APIError.badResponse }
        }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 0)
        for index in plan.indices {
            let part = partsDir.appendingPathComponent("\(index).part")
            let reader = try FileHandle(forReadingFrom: part)
            while let chunk = try reader.read(upToCount: 8 * 1024 * 1024),
                  !chunk.isEmpty {
                try writer.write(contentsOf: chunk)
            }
            try? reader.close()
        }
        try writer.close()
        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path)[.size] as? Int64) ?? -1
        try? FileManager.default.removeItem(at: partsDir)
        guard size == total else { throw APIError.badResponse }
    }

    private static func fetchRange(url: URL, token: String, etag: String?,
                                   start: Int64, end: Int64,
                                   directory: URL, index: Int) async throws -> URL {
        var request = URLRequest(url: url, timeoutInterval: 3600)
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-Range") }
        let (temp, response) = try await downloadSession.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 200 {
            // Server ignored Range: caller falls back to single stream.
            throw APIError.badResponse
        }
        guard http.statusCode == 206,
              TransferSupport.rangeMatches(
                header: http.value(forHTTPHeaderField: "Content-Range"),
                start: start, end: end) else {
            throw APIError.http(http.statusCode, "")
        }
        if let etag,
           let got = TransferSupport.strongETag(http.value(forHTTPHeaderField: "ETag")),
           got != etag {
            throw APIError.badResponse
        }
        let part = directory.appendingPathComponent("\(index).part")
        try? FileManager.default.removeItem(at: part)
        try FileManager.default.moveItem(at: temp, to: part)
        let size = (try? FileManager.default.attributesOfItem(
            atPath: part.path)[.size] as? Int64) ?? -1
        guard size == end - start + 1 else { throw APIError.badResponse }
        return part
    }

    private struct ShareRequest: Encodable {
        let fileID: Int
        let hours: Int
        enum CodingKeys: String, CodingKey {
            case fileID = "file_id"
            case hours
        }
    }
    private struct ShareResponse: Decodable { let path: String }

    /// Expiring public link for one file; returns the /s/<token> path.
    static func createShareLink(base: String, token: String,
                                fileID: Int, hours: Int) async throws -> String {
        let body = try JSONEncoder().encode(
            ShareRequest(fileID: fileID, hours: hours))
        let data = try await postJSON(base: base, path: "/api/app/share",
                                      token: token, body: body)
        guard let decoded = try? JSONDecoder().decode(ShareResponse.self, from: data)
        else { throw APIError.badResponse }
        return decoded.path
    }

    private struct AlbumShareRequest: Encodable {
        let folder: String
        let hours: Int
    }

    /// Expiring link that downloads the whole album as a zip.
    static func createAlbumShareLink(base: String, token: String,
                                     folder: String, hours: Int) async throws -> String {
        let body = try JSONEncoder().encode(
            AlbumShareRequest(folder: folder, hours: hours))
        let data = try await postJSON(base: base, path: "/api/app/share",
                                      token: token, body: body)
        guard let decoded = try? JSONDecoder().decode(ShareResponse.self, from: data)
        else { throw APIError.badResponse }
        return decoded.path
    }

    private static func getData(url: URL, token: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        let (data, response) = try await controlSession.data(for: request)
        try validate(response, data: data)
        return data
    }

    // MARK: - Data-plane requests (executed by the background session)

    static func oneShotRequest(base: String, token: String, item: UploadItem) -> URLRequest? {
        var components = URLComponents(string: "\(normalizedBase(base))/api/upload/oneshot")
        components?.queryItems = [
            URLQueryItem(name: "name", value: item.name),
            URLQueryItem(name: "folder", value: item.folder),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    static func chunkRequest(base: String, token: String, uploadID: String,
                             offset: Int64) -> URLRequest? {
        guard let url = URL(string: "\(normalizedBase(base))/api/app/upload/chunk") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        request.setValue(uploadID, forHTTPHeaderField: "X-Upload-Id")
        request.setValue(String(offset), forHTTPHeaderField: "X-Offset")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    // MARK: - Helpers

    private static func postJSON(base: String, path: String, token: String,
                                 body: Data) async throws -> Data {
        guard let url = URL(string: "\(normalizedBase(base))\(path)") else {
            throw APIError.badResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await controlSession.data(for: request)
        try validate(response, data: data)
        return data
    }

    private static func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw APIError.http(http.statusCode, body)
        }
    }

    /// Any error -> one short Arabic line for the UI. URLError and
    /// APIError are mapped; anything else becomes a generic line so
    /// raw HTML / English internals never reach the screen.
    static func friendly(_ error: Error) -> String {
        if let api = error as? APIError { return api.localizedDescription }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost,
                 .dataNotAllowed:
                return "لا يوجد اتصال بالإنترنت"
            case .timedOut: return "انتهت مهلة الاتصال، حاول ثانية"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "ما وصلنا للخادم، تأكد أن الكالي شغال"
            case .cancelled: return "أُلغيت العملية"
            default: return "صار خطأ بالاتصال"
            }
        }
        return "صار خطأ، حاول ثانية"
    }
}

// MARK: - Disk image caches (thumbs + viewed originals)

/// Disk-backed data cache with in-flight coalescing and short
/// negative caching. One fetch per key no matter how many screens ask
/// at once; failures are remembered for 60s so a missing thumb does
/// not refetch on every scroll pass. Lives in Caches: the system may
/// purge it under storage pressure, which is fine — it is a cache,
/// never the only copy of anything.
class DiskDataCache {
    private let directory: URL
    private let maxTotalBytes: Int64
    private let maxFiles: Int
    private let lock = NSLock()
    private var inflight: [String: (id: UUID, task: Task<Data?, Never>)] = [:]
    private var failures: [String: Date] = [:]
    private var lastPrune = Date.distantPast

    init(directoryName: String, maxTotalBytes: Int64, maxFiles: Int) {
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = caches.appendingPathComponent(directoryName, isDirectory: true)
        self.maxTotalBytes = maxTotalBytes
        self.maxFiles = maxFiles
    }

    private func fileURL(forKey key: String) -> URL {
        let safe = key.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent(safe.isEmpty ? "item" : safe)
    }

    func hasCached(key: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(forKey: key).path)
    }

    /// Cached bytes if present, else one coalesced fetch whose result
    /// is stored (when within `storeLimit`) before being returned.
    func data(key: String, storeLimit: Int64 = Int64.max,
              priority: TaskPriority = .userInitiated,
              fetch: @escaping @Sendable () async -> Data?) async -> Data? {
        let url = fileURL(forKey: key)
        lock.lock()
        if let existing = inflight[key] {
            lock.unlock()
            return await existing.task.value
        }
        if let failedAt = failures[key],
           Date().timeIntervalSince(failedAt) < 60 {
            lock.unlock()
            return nil
        }
        let directory = self.directory
        let task = Task<Data?, Never>.detached(priority: priority) {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
            guard let data = await fetch(), !data.isEmpty else { return nil }
            if Int64(data.count) <= storeLimit {
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
            return data
        }
        let token = UUID()
        inflight[key] = (token, task)
        lock.unlock()

        let result = await task.value
        lock.lock()
        if inflight[key]?.id == token {
            inflight[key] = nil
            failures[key] = result == nil ? Date() : nil
        }
        lock.unlock()
        return result
    }

    /// Trim oldest files when over budget. Throttled, off-main, and
    /// only ever called from prefetch paths — never on a view's path.
    func pruneIfNeeded() {
        lock.lock()
        guard Date().timeIntervalSince(lastPrune) > 600 else {
            lock.unlock()
            return
        }
        lastPrune = Date()
        lock.unlock()
        let directory = self.directory
        let maxTotalBytes = self.maxTotalBytes
        let maxFiles = self.maxFiles
        Task.detached(priority: .utility) {
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys) else { return }
            var entries: [(url: URL, size: Int64, date: Date)] = []
            var total: Int64 = 0
            for url in urls {
                let values = try? url.resourceValues(forKeys: Set(keys))
                let size = Int64(values?.fileSize ?? 0)
                entries.append((url, size,
                                values?.contentModificationDate ?? .distantPast))
                total += size
            }
            guard total > maxTotalBytes || entries.count > maxFiles else { return }
            entries.sort { $0.date < $1.date }
            var remaining = entries.count
            for entry in entries
            where total > maxTotalBytes * 4 / 5 || remaining > maxFiles * 4 / 5 {
                try? FileManager.default.removeItem(at: entry.url)
                total -= entry.size
                remaining -= 1
            }
        }
    }
}

/// Thumbnails: disk data cache + decoded-image memory cache.
/// Decoding is downsampled to the display size and prepared for
/// display off the main thread, so scrolling never pays a full-size
/// decode hitch and memory stays flat.
final class ThumbCache: DiskDataCache {
    static let shared = ThumbCache()

    private let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    private init() {
        super.init(directoryName: "RafiDriveThumbs",
                   maxTotalBytes: 256 * 1024 * 1024, maxFiles: 4000)
    }

    private func imageKey(_ key: String, _ maxPixel: Int) -> NSString {
        "\(key)@\(maxPixel)" as NSString
    }

    /// Synchronous memory hit for cell init — no placeholder flash.
    func cachedImage(key: String, maxPixel: Int) -> UIImage? {
        images.object(forKey: imageKey(key, maxPixel))
    }

    func image(key: String, maxPixel: Int,
               priority: TaskPriority = .userInitiated,
               fetchData: @escaping @Sendable () async -> Data?) async -> UIImage? {
        if let cached = cachedImage(key: key, maxPixel: maxPixel) {
            return cached
        }
        guard let data = await fetchData() else { return nil }
        let decoded = await Task.detached(priority: priority) {
            Self.decode(data, maxPixel: maxPixel)
        }.value
        if let decoded {
            let width = Int(decoded.size.width * decoded.scale)
            let height = Int(decoded.size.height * decoded.scale)
            images.setObject(decoded, forKey: imageKey(key, maxPixel),
                             cost: max(1, width * height * 4))
        }
        return decoded
    }

    /// ImageIO downsample + immediate decode: only the pixels that
    /// will be shown are ever materialised.
    nonisolated static func decode(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return UIImage(data: data) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary)
        else { return UIImage(data: data) }
        let image = UIImage(cgImage: cg)
        return image.preparingForDisplay() ?? image
    }
}

/// Viewed photo originals on disk: reopening is instant and the
/// sharp image does not re-download. Capped per item and in total;
/// videos are never stored here (they stream).
enum OriginalCache {
    static let shared = DiskDataCache(directoryName: "RafiDriveOriginals",
                                      maxTotalBytes: 600 * 1024 * 1024,
                                      maxFiles: 1000)
    static let maxItemBytes: Int64 = 48 * 1024 * 1024
}

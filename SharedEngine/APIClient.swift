import Foundation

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
    private static let controlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    static func normalizedBase(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// Try the LAN address first (1.5s budget); fall back to the tunnel URL
    /// saved in Keychain. Both point at the same Kali server, so an
    /// upload_id created on one route is valid on the other.
    static func resolveBaseURL() async throws -> (base: String, kind: ConnectionKind) {
        guard let tunnel = KeychainStore.serverURL, !tunnel.isEmpty,
              let token = KeychainStore.appToken, !token.isEmpty else {
            throw APIError.notConfigured
        }
        if await ping(base: SharedConstants.lanBaseURL, token: token, timeout: 1.5) {
            return (SharedConstants.lanBaseURL, .lan)
        }
        return (normalizedBase(tunnel), .tunnel)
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

    static func complete(base: String, token: String, uploadID: String) async throws {
        let body = try JSONEncoder().encode(CompleteRequest(uploadID: uploadID))
        _ = try await postJSON(base: base, path: "/api/app/upload/complete",
                               token: token, body: body)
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
        request.timeoutInterval = 10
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
        enum CodingKeys: String, CodingKey {
            case id, path, name, folder, size, verified, kind, w, h
            case duration, thumb
            case createdAt = "created_at"
        }
        var isPhoto: Bool { kind == "photo" }
        var isVideo: Bool { kind == "video" }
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

    static func thumbData(base: String, token: String, id: Int) async -> Data? {
        guard let url = fileURL(base: base, id: id, what: "thumb") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        guard let (data, response) = try? await controlSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// Full download to a temp file (for share sheet / save). Foreground
    /// session; the server streams decrypted chunks with Range support.
    static func downloadFile(base: String, token: String,
                             file: RemoteFile) async throws -> URL {
        guard let url = fileURL(base: base, id: file.id, what: "download")
        else { throw APIError.badResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3600
        request.setValue(token, forHTTPHeaderField: "X-App-Token")
        let (tempURL, response) = try await controlSession.download(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rafidrive-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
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

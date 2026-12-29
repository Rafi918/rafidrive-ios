import Foundation

enum UploadState: String, Codable {
    case queued
    case uploading
    case paused
    case failed
    case done
    /// Skipped: identical content was already uploaded (dedup hit).
    case duplicate

    var arabicLabel: String {
        switch self {
        case .queued: return "بالانتظار"
        case .uploading: return "يرفع…"
        case .paused: return "متوقف"
        case .failed: return "فشل"
        case .done: return "تم"
        case .duplicate: return "موجود مسبقاً"
        }
    }
}

/// One file in the upload queue. Persisted as JSON in the App Group so the
/// queue survives app termination, reboot and Share Extension hand-off.
struct UploadItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var folder: String
    var size: Int64
    /// File name inside the App Group Inbox (relative, never an absolute path,
    /// because the container path changes between installs).
    var inboxFileName: String
    var state: UploadState = .queued
    var bytesSent: Int64 = 0
    /// Server-side upload id for chunked uploads; nil for one-shot / not started.
    var uploadID: String?
    var chunkSize: Int64 = SharedConstants.defaultChunkSize
    /// Offsets of chunks the server has acknowledged (HTTP 2xx).
    var completedOffsets: [Int64] = []
    var retryCount: Int = 0
    /// SHA-256 fingerprint, computed before upload for dedup.
    var contentHash: String?
    /// True when enqueued by auto-backup (Wi-Fi-only gate applies).
    /// Optional so old persisted queues still decode.
    var isAutoBackup: Bool?
    var errorMessage: String?
    var createdAt: Date = Date()
    /// PhotoKit local identifier for auto-backup items. Optional so
    /// queues written before per-asset tracking still decode.
    var sourceAssetID: String? = nil
    /// True after the server accepted the bytes (`complete` / one-shot
    /// 2xx) but before verification confirms the file is stored.
    /// Optional so old persisted queues still decode.
    var awaitingVerification: Bool? = nil
    /// Server job id returned by complete / one-shot, kept so a
    /// relaunch can resume verification without re-uploading.
    var serverJobID: String? = nil

    /// Honour the size stored on the item so a queue written under the
    /// old 8 MiB one-shot limit still resumes as one-shot, while new
    /// items use the current 32 MiB threshold.
    var isChunked: Bool {
        if uploadID != nil { return true }
        return size > SharedConstants.oneShotLimit
    }

    var progress: Double {
        guard size > 0 else { return state == .done ? 1 : 0 }
        return min(1, Double(bytesSent) / Double(size))
    }

    var localURL: URL? {
        SharedConstants.inboxURL?.appendingPathComponent(inboxFileName)
    }

    /// All chunk offsets for this file, in order.
    var allChunkOffsets: [Int64] {
        guard chunkSize > 0, size > 0 else { return [] }
        var offsets: [Int64] = []
        var offset: Int64 = 0
        while offset < size {
            offsets.append(offset)
            offset += chunkSize
        }
        return offsets
    }

    func chunkLength(at offset: Int64) -> Int64 {
        // Clamp: a stale offset (chunkSize changed, edited file) must
        // not produce a negative length.
        max(0, min(chunkSize, size - offset))
    }

    /// Bytes covered by acknowledged chunks (duplicates counted once).
    var completedBytes: Int64 {
        Set(completedOffsets).reduce(0) { $0 + chunkLength(at: $1) }
    }
}

/// Metadata stamped into `URLSessionTask.taskDescription`. This is how a
/// relaunched app knows which queue item / chunk a background task belongs
/// to — taskDescription survives process death, in-memory maps do not.
struct TaskMeta: Codable {
    enum Kind: String, Codable { case oneShot, chunk }
    var itemID: UUID
    var kind: Kind
    var offset: Int64
    var length: Int64
    /// Temp chunk file name (chunk kind only), deleted after success.
    var chunkFileName: String?

    var encoded: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ string: String?) -> TaskMeta? {
        guard let string, let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TaskMeta.self, from: data)
    }
}

enum ByteFormat {
    /// One shared formatter: allocating a ByteCountFormatter per call
    /// (several per queue row, several times a second while uploading)
    /// is needlessly expensive. The lock makes the shared instance safe
    /// from any thread; contention is negligible.
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
    private static let lock = NSLock()

    static func string(_ bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(fromByteCount: bytes)
    }

    /// Short, spaceless form for tight cells (stats card):
    /// "297MB", "1.2GB", "850KB" — at most 6 characters, so the
    /// value never truncates to "297…" the way the localised
    /// "297.4 MB" did in a quarter-width cell. 1000-based, like
    /// ByteCountFormatter's .file style above.
    static func compact(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = Double(max(bytes, 0))
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        if value >= 999.5, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        let text: String
        if unit == 0 || value >= 100 {
            text = String(Int(value.rounded()))
        } else if value >= 10 {
            text = String(format: "%.1f", value)
        } else {
            text = String(format: "%.2f", value)
        }
        // Trim a trailing ".0"/"0" so "1.0GB" reads "1GB".
        var trimmed = text
        if trimmed.contains(".") {
            while trimmed.hasSuffix("0") { trimmed.removeLast() }
            if trimmed.hasSuffix(".") { trimmed.removeLast() }
        }
        return trimmed + units[unit]
    }
}

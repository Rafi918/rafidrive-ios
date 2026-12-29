import Foundation

/// Shared transfer math for upload chunking and ranged downloads.
/// Kept free of UIKit so the Share Extension and unit mirrors can
/// use the same rules as the engines.
enum TransferSupport {
    /// Parallel connections per host. LAN to Kali is plain HTTP/1.1,
    /// so extra connections are real sockets, not just HTTP/2 streams.
    static let connectionsPerHost = 8

    /// Server advertises 8 MiB but accepts 16 MiB (`MAX_CHUNK_BYTES`).
    /// Larger pieces cut tunnel round-trips in half. A 413 falls back.
    static let maxUploadChunkBytes: Int64 = 16 * 1024 * 1024

    /// Files at or below this size skip chunk init/status/complete.
    /// One-shot retry restarts from zero; 32 MiB is a cheap redo.
    static let oneShotLimit: Int64 = 32 * 1024 * 1024

    /// Range-split downloads above this size when the server proves
    /// Range support. Assembly cost below this is not worth it.
    static let downloadSegmentThreshold: Int64 = 8 * 1024 * 1024

    /// Target segment size. Parallelism is capped by connections,
    /// not by segment count; 32 MiB keeps retry cheap and wakes the
    /// background session often enough for honest progress.
    static let downloadSegmentBytes: Int64 = 32 * 1024 * 1024

    /// Hashing a multi-GB file before the first byte used to stall
    /// every large upload. Small files still hash first (cheap dedup).
    static let hashBeforeUploadLimit: Int64 = 32 * 1024 * 1024

    static func preferredUploadChunkSize(advertised: Int64) -> Int64 {
        if advertised <= 0 { return maxUploadChunkBytes }
        if advertised < maxUploadChunkBytes { return maxUploadChunkBytes }
        return advertised
    }

    static func parseContentRange(_ header: String?)
        -> (start: Int64, end: Int64, total: Int64?)? {
        guard var value = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.lowercased().hasPrefix("bytes ") {
            value = String(value.dropFirst(6))
        }
        let parts = value.split(separator: "/", maxSplits: 1)
        guard let range = parts.first else { return nil }
        let bounds = range.split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0, end >= start else { return nil }
        let total: Int64?
        if parts.count == 2, parts[1] != "*" {
            total = Int64(parts[1])
        } else {
            total = nil
        }
        return (start, end, total)
    }

    static func rangeMatches(header: String?, start: Int64, end: Int64) -> Bool {
        guard let parsed = parseContentRange(header) else { return false }
        return parsed.start == start && parsed.end == end
    }

    static func strongETag(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, !raw.hasPrefix("W/") else { return nil }
        return raw
    }

    /// Inclusive segments covering `total` bytes.
    static func segmentPlan(total: Int64,
                            target: Int64 = downloadSegmentBytes)
        -> [(start: Int64, end: Int64)] {
        guard total > 0 else { return [] }
        let size = max(target, 1)
        var segments: [(Int64, Int64)] = []
        var start: Int64 = 0
        while start < total {
            let end = min(total - 1, start + size - 1)
            segments.append((start, end))
            start = end + 1
        }
        return segments
    }
}

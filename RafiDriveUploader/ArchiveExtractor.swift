import Compression
import Foundation
import PLzmaSDK
import UnrarKit
import zlib

/// Archive extraction, pure Swift + Apple's Compression framework —
/// no third-party dependency to break the unsigned Bitrise build.
///
/// Supported, all free and in-app:
/// - ZIP: stored + deflate, ZIP64, ZipCrypto password (pure Swift).
/// - TAR / GZ / TAR.GZ: pure Swift + Apple Compression.
/// - 7z / XZ (incl. password, multivolume): PLzmaSDK — MIT wrapper
///   over the public-domain LZMA SDK, native C++ speed.
/// - RAR / RAR5 (incl. password): UnrarKit — BSD wrapper over UnRAR
///   (extract-only license, exactly our use).
/// Safety (Rafi's rule: clear, easy, no holes): entry-count and
/// total-size caps checked BEFORE extracting, zip-bomb ratio check,
/// path-traversal rejection, symlink sweep after extraction, and a
/// plain Arabic reason for every refusal. See docs/ARCHIVES.md.
enum ArchiveError: LocalizedError {
    case unsupported(String)
    case passwordNeeded
    case wrongPassword
    case corrupt(String)
    case tooBig(String)
    case unsafe(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let ext):
            return "فك ضغط \(ext) غير مدعوم — المدعوم: ZIP و7z وRAR وTAR وGZ وXZ"
        case .passwordNeeded: return "الأرشيف محمي بكلمة مرور"
        case .wrongPassword: return "كلمة المرور غلط"
        case .corrupt(let why): return "الأرشيف تالف: \(why)"
        case .tooBig(let why): return why
        case .unsafe(let why): return why
        }
    }
}

enum ArchiveExtractor {
    static let supportedExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "7z", "xz", "rar"]
    static let knownUnsupported: Set<String> = [
        "bz2", "zst", "lz4", "cab", "iso",
    ]

    /// Hard caps, checked before a single byte is written.
    static let maxEntries = 10_000
    static let maxTotalBytes: Int64 = 20 * 1024 * 1024 * 1024  // 20 GiB
    /// ZIP/TAR/GZ load the archive into RAM. On a 6 GB phone a
    /// multi-gigabyte in-memory extract jetsams the app; 7z/RAR
    /// stay file-backed and keep the larger cap.
    static let maxInMemoryBytes: Int64 = 256 * 1024 * 1024
    /// Incremental extraction budget on the A14: stream to disk in
    /// 64 KiB chunks and keep at most one archive open at a time.
    static let streamChunk = 64 * 1024
    private static let extractLock = NSLock()

    /// Refuse bombs and oversize archives with a clear reason.
    nonisolated private static func checkLimits(entries: Int,
                                                totalBytes: Int64,
                                                compressedBytes: Int64) throws {
        if entries > maxEntries {
            throw ArchiveError.tooBig(
                "الأرشيف بيه ملفات هواية (\(entries)) — الحد \(maxEntries) ملف")
        }
        if totalBytes > maxTotalBytes {
            throw ArchiveError.tooBig(
                "حجم الأرشيف بعد الفك أكبر من ٢٠ جيجا — ما أفكه حتى ما يملي جهازك")
        }
        // Classic zip bomb: tiny archive, gigantic output.
        if compressedBytes > 0, totalBytes > 1024 * 1024 * 1024,
           totalBytes / max(1, compressedBytes) > 200 {
            throw ArchiveError.unsafe(
                "هذا الأرشيف مشبوه: حجمه صغير ويفك لحجم ضخم — ما فكيته لحماية جهازك")
        }
    }

    /// After extraction: delete anything that escaped the folder or
    /// is a symlink pointing outside it. Returns real file count.
    nonisolated private static func sweep(_ destination: URL) throws -> Int {
        let fm = FileManager.default
        var count = 0
        var total: Int64 = 0
        guard let walker = fm.enumerator(
            at: destination,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey,
                                         .isRegularFileKey]) else { return 0 }
        for case let url as URL in walker {
            let values = try? url.resourceValues(
                forKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey])
            if values?.isSymbolicLink == true {
                try? fm.removeItem(at: url)   // links never survive
                continue
            }
            guard isInside(url, base: destination) else {
                try? fm.removeItem(at: url)
                continue
            }
            if values?.isRegularFile == true {
                count += 1
                total += Int64(values?.fileSize ?? 0)
                if count > maxEntries || total > maxTotalBytes {
                    throw ArchiveError.tooBig(
                        "الأرشيف أكبر من الحد الآمن — وقفت الفك")
                }
            }
        }
        return count
    }

    static func isArchive(_ name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return supportedExtensions.contains(ext) || knownUnsupported.contains(ext)
    }

    /// Extract into `destination` (created). Returns extracted file
    /// count. Runs off the main actor; call from a detached task.
    nonisolated static func extract(file: URL, to destination: URL,
                                    password: String?) throws -> Int {
        extractLock.lock()
        defer { extractLock.unlock() }
        let name = file.lastPathComponent.lowercased()
        let work = destination.appendingPathComponent(
            ".extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let count: Int
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") {
            let tar = work.appendingPathComponent("payload.tar")
            try gunzipFile(file, to: tar)
            count = try extractTar(file: tar, to: work)
        } else {
            switch file.pathExtension.lowercased() {
            case "7z", "xz":
                count = try extractSevenZip(file: file, to: work,
                                            password: password)
            case "rar":
                count = try extractRar(file: file, to: work,
                                       password: password)
            case "zip":
                count = try extractZip(file: file, to: work, password: password)
            case "tar":
                count = try extractTar(file: file, to: work)
            case "gz":
                let inner = String(file.lastPathComponent.dropLast(3))
                try gunzipFile(file, to: work.appendingPathComponent(
                    DownloadEngine.sanitized(inner)))
                count = 1
            default:
                throw ArchiveError.unsupported(file.pathExtension.uppercased())
            }
        }
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: true)
        let children = try FileManager.default.contentsOfDirectory(
            at: work, includingPropertiesForKeys: nil)
        for child in children {
            let target = destination.appendingPathComponent(child.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: child, to: target)
        }
        return count
    }

    // MARK: - Shared

    nonisolated private static func loadInMemory(_ file: URL) throws -> Data {
        let size = (try? FileManager.default.attributesOfItem(
            atPath: file.path)[.size] as? Int64) ?? 0
        if size > maxInMemoryBytes {
            throw ArchiveError.tooBig(
                "الأرشيف أكبر من الحد الآمن للذاكرة — فكّه على جهاز أوسع")
        }
        return try Data(contentsOf: file)
    }

    /// Join an entry path safely: reject traversal instead of stripping it.
    nonisolated static func safeURL(_ base: URL, _ entry: String) -> URL? {
        guard let parts = FileNameSafety.archiveEntryComponents(entry) else { return nil }
        var url = base
        for part in parts {
            url.appendPathComponent(part)
        }
        return isInside(url, base: base) ? url : nil
    }

    /// `hasPrefix(base.path)` treated `/extract` and `/extract-evil`
    /// as the same folder. Require a path-separator boundary.
    nonisolated static func isInside(_ url: URL, base: URL) -> Bool {
        let basePath = base.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == basePath { return true }
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        return path.hasPrefix(prefix)
    }

    nonisolated private static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// Raw DEFLATE (RFC 1951) via Apple's Compression framework.
    nonisolated private static func inflate(_ data: Data,
                                            expectedSize: Int) throws -> Data {
        guard expectedSize >= 0 else { throw ArchiveError.corrupt("deflate size") }
        guard expectedSize > 0 else { return Data() }
        if expectedSize > Int(maxInMemoryBytes) {
            throw ArchiveError.tooBig("ملف داخل الأرشيف أكبر من الحد الآمن للذاكرة")
        }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, expectedSize, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else {
            throw ArchiveError.corrupt("deflate")
        }
        return output
    }

    nonisolated private static func crc32(of data: Data) -> UInt32 {
        data.withUnsafeBytes { raw -> UInt32 in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return 0
            }
            return UInt32(zlib.crc32(0, base, uInt(data.count)))
        }
    }

    nonisolated private static func gunzipFile(_ file: URL, to destination: URL) throws {
        let data = try loadInMemory(file)
        let raw = try gunzip(data)
        try raw.write(to: destination, options: .atomic)
    }

    // MARK: - GZIP

    nonisolated private static func gunzip(_ data: Data) throws -> Data {
        guard data.count > 18, data[0] == 0x1f, data[1] == 0x8b, data[2] == 8
        else { throw ArchiveError.corrupt("gzip header") }
        let flags = data[3]
        var offset = 10
        if flags & 0x04 != 0 {  // FEXTRA
            guard offset + 2 <= data.count else { throw ArchiveError.corrupt("gzip") }
            offset += 2 + Int(data[offset]) + (Int(data[offset + 1]) << 8)
        }
        if flags & 0x08 != 0 {  // FNAME
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {  // FCOMMENT
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }  // FHCRC
        guard offset < data.count - 8 else { throw ArchiveError.corrupt("gzip") }
        // ISIZE (last 4 bytes) is the uncompressed size mod 2^32.
        let isize = Int(UInt32(data[data.count - 4])
            | UInt32(data[data.count - 3]) << 8
            | UInt32(data[data.count - 2]) << 16
            | UInt32(data[data.count - 1]) << 24)
        let body = data.subdata(in: offset..<(data.count - 8))
        // ISIZE is uncompressed size mod 2^32, so it is only a hint.
        if isize > 0, isize <= Int(maxInMemoryBytes), data.count < Int(UInt32.max) {
            if let inflated = try? inflate(body, expectedSize: isize) {
                return inflated
            }
        }
        // Unknown size: grow geometrically, never past the RAM cap.
        var capacity = max(body.count * 4, 1 << 20)
        let cap = Int(maxInMemoryBytes)
        while capacity <= cap {
            if let out = try? inflate(body, expectedSize: capacity) { return out }
            if capacity > cap / 2 { break }
            capacity *= 2
        }
        throw ArchiveError.corrupt("gzip body")
    }

    // MARK: - TAR

    nonisolated private static func extractTar(file: URL, to base: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var count = 0
        var entries = 0
        var total: Int64 = 0
        var seen: Set<String> = []
        var longName: String?
        let compressed = (try? FileManager.default.attributesOfItem(
            atPath: file.path)[.size] as? Int64) ?? 0
        while true {
            guard let header = try handle.read(upToCount: 512), header.count == 512 else { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            func field(_ start: Int, _ length: Int) -> String {
                let bytes = header.subdata(in: start..<(start + length))
                return String(bytes: bytes.prefix(while: { $0 != 0 }),
                              encoding: .utf8) ?? ""
            }
            var name = field(0, 100)
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let sizeText = field(124, 12).trimmingCharacters(in: .whitespaces)
            guard let size = Int64(sizeText, radix: 8), size >= 0 else {
                throw ArchiveError.corrupt("tar size")
            }
            let type = header[156]
            entries += 1
            if entries > maxEntries {
                throw ArchiveError.tooBig(
                    "الأرشيف بيه ملفات هواية (\(entries)) — الحد \(maxEntries) ملف")
            }
            if size > maxInMemoryBytes {
                throw ArchiveError.tooBig("ملف داخل الأرشيف أكبر من الحد الآمن للذاكرة")
            }
            let body = try handle.read(upToCount: Int(size)) ?? Data()
            guard Int64(body.count) == size else { throw ArchiveError.corrupt("tar entry") }
            let pad = Int((512 - (size % 512)) % 512)
            if pad > 0 { _ = try handle.read(upToCount: pad) }
            switch type {
            case 0x4C:
                longName = String(bytes: body.prefix(while: { $0 != 0 }), encoding: .utf8)
            case 0x78:
                if let text = String(bytes: body, encoding: .utf8),
                   let range = text.range(of: " path=") {
                    let rest = text[range.upperBound...]
                    longName = rest.split(separator: "\n").first.map(String.init)
                }
            case 0x30, 0:
                let entryName = longName ?? name
                longName = nil
                guard let url = safeURL(base, entryName), !entryName.hasSuffix("/") else {
                    throw ArchiveError.unsafe(
                        "الأرشيف بيه مسارات خطرة — ما فكيته لحماية جهازك")
                }
                let normalized = url.standardizedFileURL.path
                if !seen.insert(normalized).inserted {
                    throw ArchiveError.unsafe("الأرشيف بيه مسارات مكررة")
                }
                total += size
                try checkLimits(entries: entries, totalBytes: total,
                                compressedBytes: compressed)
                try write(body, to: url)
                count += 1
            default:
                longName = nil
            }
        }
        return count
    }

    nonisolated private static func extractTar(data: Data, to base: URL) throws -> Int {
        var offset = 0
        var count = 0
        var entries = 0
        var total: Int64 = 0
        var seen: Set<String> = []
        var longName: String?
        while offset + 512 <= data.count {
            let header = data.subdata(in: offset..<(offset + 512))
            if header.allSatisfy({ $0 == 0 }) { break }
            func field(_ start: Int, _ length: Int) -> String {
                let bytes = header.subdata(in: start..<(start + length))
                return String(bytes: bytes.prefix(while: { $0 != 0 }),
                              encoding: .utf8) ?? ""
            }
            var name = field(0, 100)
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let sizeText = field(124, 12).trimmingCharacters(in: .whitespaces)
            guard let parsed = Int64(sizeText, radix: 8), parsed >= 0 else {
                throw ArchiveError.corrupt("tar size")
            }
            let size = Int(parsed)
            let type = header[156]
            offset += 512
            entries += 1
            if entries > maxEntries {
                throw ArchiveError.tooBig(
                    "الأرشيف بيه ملفات هواية (\(entries)) — الحد \(maxEntries) ملف")
            }
            guard size >= 0, offset <= data.count, size <= data.count - offset else {
                throw ArchiveError.corrupt("tar entry")
            }
            let body = data.subdata(in: offset..<(offset + size))
            let padded = ((size + 511) / 512) * 512
            guard padded >= size, offset + padded >= offset else {
                throw ArchiveError.corrupt("tar padding")
            }
            offset += padded
            switch type {
            case 0x4C:  // 'L' GNU long name
                longName = String(bytes: body.prefix(while: { $0 != 0 }),
                                  encoding: .utf8)
            case 0x78:  // 'x' pax extended header: look for path=
                if let text = String(bytes: body, encoding: .utf8),
                   let range = text.range(of: " path=") {
                    let rest = text[range.upperBound...]
                    longName = rest.split(separator: "\n").first.map(String.init)
                }
            case 0x30, 0:  // '0' or NUL: regular file
                let entryName = longName ?? name
                longName = nil
                guard let url = safeURL(base, entryName), !entryName.hasSuffix("/") else {
                    throw ArchiveError.unsafe(
                        "الأرشيف بيه مسارات خطرة — ما فكيته لحماية جهازك")
                }
                let normalized = url.standardizedFileURL.path
                if !seen.insert(normalized).inserted {
                    throw ArchiveError.unsafe("الأرشيف بيه مسارات مكررة")
                }
                total += Int64(size)
                try checkLimits(entries: entries, totalBytes: total,
                                compressedBytes: Int64(data.count))
                try write(body, to: url)
                count += 1
            default:
                longName = nil  // directories/links: parents auto-created
            }
        }
        return count
    }

    // MARK: - ZIP

    nonisolated private static func require(_ d: Data, _ o: Int, _ n: Int) throws {
        guard o >= 0, n >= 0, o + n <= d.count else {
            throw ArchiveError.corrupt("zip truncated")
        }
    }
    nonisolated private static func u16(_ d: Data, _ o: Int) throws -> Int {
        try require(d, o, 2)
        return Int(d[o]) | Int(d[o + 1]) << 8
    }
    nonisolated private static func u32(_ d: Data, _ o: Int) throws -> Int64 {
        try require(d, o, 4)
        return Int64(UInt32(d[o]) | UInt32(d[o + 1]) << 8
            | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24)
    }

    nonisolated private static func extractZip(file: URL, to base: URL,
                                               password: String?) throws -> Int {
        try extractZip(data: try loadInMemory(file), to: base, password: password)
    }

    nonisolated private static func extractZip(data: Data, to base: URL,
                                               password: String?) throws -> Int {
        // Find End Of Central Directory (scan last 64 KiB + comment).
        var eocd: Int?
        let floor = max(0, data.count - 65_557)
        var i = data.count - 22
        while i >= floor {
            if try u32(data, i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw ArchiveError.corrupt("zip directory") }
        var cursor = Int(try u32(data, eocd + 16))
        let total = try u16(data, eocd + 10)
        if total > maxEntries {
            throw ArchiveError.tooBig(
                "الأرشيف بيه ملفات هواية (\(total)) — الحد \(maxEntries) ملف")
        }
        var declaredTotal: Int64 = 0
        var count = 0
        for _ in 0..<total {
            guard cursor + 46 <= data.count, try u32(data, cursor) == 0x0201_4b50
            else { throw ArchiveError.corrupt("zip entry") }
            let flags = try u16(data, cursor + 8)
            let method = try u16(data, cursor + 10)
            let modTime = try u16(data, cursor + 12)
            let crc = try u32(data, cursor + 16)
            var compSize = try u32(data, cursor + 20)
            var rawSize = try u32(data, cursor + 24)
            let nameLen = try u16(data, cursor + 28)
            let extraLen = try u16(data, cursor + 30)
            let commentLen = try u16(data, cursor + 32)
            var localOffset = try u32(data, cursor + 42)
            let nameStart = cursor + 46
            try require(data, nameStart, nameLen + extraLen + commentLen)
            let name = String(
                bytes: data.subdata(in: nameStart..<(nameStart + nameLen)),
                encoding: .utf8) ?? "ملف"
            // ZIP64 extra field (0x0001): 8-byte sizes in order.
            var extra = nameStart + nameLen
            let extraEnd = extra + extraLen
            while extra + 4 <= extraEnd {
                let tag = try u16(data, extra), len = try u16(data, extra + 2)
                if tag == 0x0001 {
                    var p = extra + 4
                    func next64() throws -> Int64 {
                        try require(data, p, 8)
                        defer { p += 8 }
                        var v: UInt64 = 0
                        for k in 0..<8 { v |= UInt64(data[p + k]) << (8 * k) }
                        guard v <= UInt64(Int64.max) else {
                            throw ArchiveError.corrupt("zip64 overflow")
                        }
                        return Int64(v)
                    }
                    if rawSize == 0xFFFF_FFFF { rawSize = try next64() }
                    if compSize == 0xFFFF_FFFF { compSize = try next64() }
                    if localOffset == 0xFFFF_FFFF { localOffset = try next64() }
                }
                if tag == 0x9901 {  // AES encryption marker
                    throw ArchiveError.unsupported("ZIP-AES")
                }
                extra += 4 + len
            }
            cursor = nameStart + nameLen + extraLen + commentLen
            guard rawSize >= 0, compSize >= 0, localOffset >= 0 else {
                throw ArchiveError.corrupt("zip size")
            }
            let (nextTotal, overflow) = declaredTotal.addingReportingOverflow(rawSize)
            guard !overflow else { throw ArchiveError.corrupt("zip total") }
            declaredTotal = nextTotal
            try checkLimits(entries: total, totalBytes: declaredTotal,
                            compressedBytes: Int64(data.count))
            if rawSize > maxInMemoryBytes || compSize > maxInMemoryBytes {
                throw ArchiveError.tooBig(
                    "ملف داخل الأرشيف أكبر من الحد الآمن للذاكرة")
            }
            if name.hasSuffix("/") { continue }
            // Local header: data follows its own name/extra lengths.
            guard localOffset <= Int64(Int.max) else {
                throw ArchiveError.corrupt("zip local header")
            }
            let local = Int(localOffset)
            guard local >= 0, local <= data.count - 30,
                  try u32(data, local) == 0x0403_4b50
            else { throw ArchiveError.corrupt("zip local header") }
            let nameExtra = (try u16(data, local + 26)) + (try u16(data, local + 28))
            guard local <= data.count - 30 - nameExtra else {
                throw ArchiveError.corrupt("zip local header")
            }
            let dataStart = local + 30 + nameExtra
            guard dataStart >= 0, compSize <= Int64(Int.max),
                  dataStart <= data.count,
                  Int(compSize) <= data.count - dataStart else {
                throw ArchiveError.corrupt("zip data")
            }
            var body = data.subdata(in: dataStart..<(dataStart + Int(compSize)))
            if flags & 0x1 != 0 {  // traditional ZipCrypto
                guard let password, !password.isEmpty else {
                    throw ArchiveError.passwordNeeded
                }
                body = try zipCryptoDecrypt(body, password: password,
                                            checkByte: flags & 0x8 != 0
                                                ? UInt8((modTime >> 8) & 0xff)
                                                : UInt8((crc >> 24) & 0xff))
            }
            let plain: Data
            switch method {
            case 0: plain = body
            case 8:
                guard rawSize <= Int64(Int.max) else {
                    throw ArchiveError.corrupt("zip size")
                }
                plain = try inflate(body, expectedSize: Int(rawSize))
            default: throw ArchiveError.unsupported("ZIP method \(method)")
            }
            guard Int64(plain.count) == rawSize else {
                throw ArchiveError.corrupt("zip length")
            }
            if crc != 0, crc32(of: plain) != UInt32(truncatingIfNeeded: crc) {
                throw ArchiveError.corrupt("zip crc")
            }
            guard let url = safeURL(base, name) else {
                throw ArchiveError.unsafe(
                    "الأرشيف بيه مسارات خطرة — ما فكيته لحماية جهازك")
            }
            try write(plain, to: url)
            count += 1
        }
        return count
    }

    // MARK: - 7z / XZ (PLzmaSDK, native speed)

    nonisolated private static func extractSevenZip(
        file: URL, to destination: URL, password: String?) throws -> Int {
        do {
            let stream = try InStream(path: Path(file.path))
            let type: FileType = file.pathExtension.lowercased() == "xz"
                ? .xz : .sevenZ
            let decoder = try Decoder(stream: stream, fileType: type)
            if let password, !password.isEmpty {
                try decoder.setPassword(password)
            }
            guard try decoder.open() else {
                throw ArchiveError.corrupt("7z")
            }
            let items = try decoder.items()
            let count = Int(try decoder.count())
            var total: Int64 = 0
            var encrypted = false
            for index in 0..<count {
                let item = try decoder.item(at: Size(index))
                total += Int64(item.size)
                if item.encrypted { encrypted = true }
            }
            if encrypted, password == nil || password?.isEmpty == true {
                throw ArchiveError.passwordNeeded
            }
            let compressed = (try? FileManager.default.attributesOfItem(
                atPath: file.path)[.size] as? Int64) ?? nil
            try checkLimits(entries: count, totalBytes: total,
                            compressedBytes: compressed ?? 0)
            guard try decoder.extract(items: items,
                                      to: Path(destination.path)) else {
                throw ArchiveError.corrupt("7z extract")
            }
            return try sweep(destination)
        } catch let error as ArchiveError {
            throw error
        } catch {
            // PLzmaSDK throws its own Exception type; map the common
            // password case, keep everything else plain and honest.
            let text = "\(error)".lowercased()
            if text.contains("password") || text.contains("crypto") {
                throw (password == nil || password?.isEmpty == true)
                    ? ArchiveError.passwordNeeded
                    : ArchiveError.wrongPassword
            }
            throw ArchiveError.corrupt("7z")
        }
    }

    // MARK: - RAR / RAR5 (UnrarKit, extract-only)

    nonisolated private static func extractRar(
        file: URL, to destination: URL, password: String?) throws -> Int {
        let archive: URKArchive
        do {
            archive = try URKArchive(url: file)
        } catch {
            throw ArchiveError.corrupt("RAR")
        }
        if let password, !password.isEmpty {
            archive.password = password
        }
        if archive.isPasswordProtected(),
           password == nil || password?.isEmpty == true {
            throw ArchiveError.passwordNeeded
        }
        let infos: [URKFileInfo]
        do {
            infos = try archive.listFileInfo()
        } catch {
            throw (password == nil || password?.isEmpty == true)
                ? ArchiveError.passwordNeeded
                : ArchiveError.wrongPassword
        }
        let total = infos.reduce(Int64(0)) { $0 + $1.uncompressedSize }
        let compressed = (try? FileManager.default.attributesOfItem(
            atPath: file.path)[.size] as? Int64) ?? nil
        try checkLimits(entries: infos.count, totalBytes: total,
                        compressedBytes: compressed ?? 0)
        // Reject traversal names before UnRAR writes anything.
        for info in infos {
            guard let name = info.filename, !name.isEmpty else {
                throw ArchiveError.unsafe(
                    "الأرشيف بيه ملف بلا اسم — ما فكيته لحماية جهازك")
            }
            if name.hasPrefix("/") || name.split(separator: "/").contains("..") {
                throw ArchiveError.unsafe(
                    "الأرشيف بيه مسارات خطرة — ما فكيته لحماية جهازك")
            }
        }
        do {
            try archive.extractFiles(to: destination.path, overwrite: true)
        } catch {
            throw (password == nil || password?.isEmpty == true)
                ? ArchiveError.passwordNeeded
                : ArchiveError.wrongPassword
        }
        return try sweep(destination)
    }

    // MARK: - ZipCrypto (traditional PKWARE stream cipher)

    nonisolated private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    nonisolated private static func zipCryptoDecrypt(
        _ data: Data, password: String, checkByte: UInt8) throws -> Data {
        guard data.count >= 12 else { throw ArchiveError.corrupt("zipcrypto") }
        var key0: UInt32 = 0x1234_5678
        var key1: UInt32 = 0x2345_6789
        var key2: UInt32 = 0x3456_7890
        func crc32(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
            crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
        }
        func update(_ byte: UInt8) {
            key0 = crc32(key0, byte)
            key1 = key1 &+ (key0 & 0xff)
            key1 = key1 &* 134_775_813 &+ 1
            key2 = crc32(key2, UInt8((key1 >> 24) & 0xff))
        }
        for byte in password.utf8 { update(byte) }
        var out = Data(capacity: data.count - 12)
        for (index, cipher) in data.enumerated() {
            let temp = key2 | 2
            let plain = cipher ^ UInt8(((temp &* (temp ^ 1)) >> 8) & 0xff)
            update(plain)
            if index == 11, plain != checkByte {
                throw ArchiveError.wrongPassword
            }
            if index >= 12 { out.append(plain) }
        }
        return out
    }
}

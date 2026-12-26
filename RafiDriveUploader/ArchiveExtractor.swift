import Compression
import Foundation

/// Archive extraction, pure Swift + Apple's Compression framework —
/// no third-party dependency to break the unsigned Bitrise build.
///
/// Supported honestly:
/// - ZIP: stored + deflate, ZIP64 sizes, traditional ZipCrypto
///   password. AES-encrypted ZIP entries are detected and refused
///   with a clear message (no AES-zip implementation here).
/// - TAR: ustar + GNU long names + pax path records.
/// - GZ / TAR.GZ / TGZ: gzip container over raw deflate.
/// Not supported, and the UI says so instead of failing silently:
/// RAR (proprietary format, no free iOS decoder in-tree), 7z and
/// BZ2/XZ containers (need a heavy library; adding an untested SPM
/// dependency risks the whole build). See docs/DOWNLOAD_SPEED.md.
enum ArchiveError: LocalizedError {
    case unsupported(String)
    case passwordNeeded
    case wrongPassword
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let ext):
            return "فك ضغط \(ext) غير مدعوم بعد — المدعوم: ZIP وTAR وGZ"
        case .passwordNeeded: return "الأرشيف محمي بكلمة مرور"
        case .wrongPassword: return "كلمة المرور غلط"
        case .corrupt(let why): return "الأرشيف تالف: \(why)"
        }
    }
}

enum ArchiveExtractor {
    static let supportedExtensions: Set<String> = ["zip", "tar", "gz", "tgz"]
    static let knownUnsupported: Set<String> = [
        "rar", "7z", "bz2", "xz", "zst", "lz4", "cab", "iso",
    ]

    static func isArchive(_ name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return supportedExtensions.contains(ext) || knownUnsupported.contains(ext)
    }

    /// Extract into `destination` (created). Returns extracted file
    /// count. Runs off the main actor; call from a detached task.
    nonisolated static func extract(file: URL, to destination: URL,
                                    password: String?) throws -> Int {
        let name = file.lastPathComponent.lowercased()
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: true)
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") {
            let tar = try gunzip(try Data(contentsOf: file))
            return try extractTar(data: tar, to: destination)
        }
        switch file.pathExtension.lowercased() {
        case "zip":
            return try extractZip(data: try Data(contentsOf: file),
                                  to: destination, password: password)
        case "tar":
            return try extractTar(data: try Data(contentsOf: file), to: destination)
        case "gz":
            let raw = try gunzip(try Data(contentsOf: file))
            let inner = String(file.lastPathComponent.dropLast(3))
            try raw.write(to: destination.appendingPathComponent(
                DownloadEngine.sanitized(inner)))
            return 1
        default:
            throw ArchiveError.unsupported(file.pathExtension.uppercased())
        }
    }

    // MARK: - Shared

    /// Join an entry path safely: no absolute paths, no `..` escape.
    nonisolated private static func safeURL(_ base: URL, _ entry: String) -> URL? {
        var url = base
        for part in entry.split(separator: "/") {
            if part == ".." || part == "." { continue }
            url.appendPathComponent(String(part))
        }
        return url.path.hasPrefix(base.path) ? url : nil
    }

    nonisolated private static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// Raw DEFLATE (RFC 1951) via Apple's Compression framework.
    nonisolated private static func inflate(_ data: Data,
                                            expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { return Data() }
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
        if isize > 0 { return try inflate(body, expectedSize: isize) }
        // Unknown size: grow geometrically.
        var capacity = max(body.count * 4, 1 << 20)
        while capacity <= 1 << 31 {
            if let out = try? inflate(body, expectedSize: capacity) { return out }
            capacity *= 2
        }
        throw ArchiveError.corrupt("gzip body")
    }

    // MARK: - TAR

    nonisolated private static func extractTar(data: Data, to base: URL) throws -> Int {
        var offset = 0
        var count = 0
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
            let size = Int(sizeText, radix: 8) ?? 0
            let type = header[156]
            offset += 512
            guard offset + size <= data.count else {
                throw ArchiveError.corrupt("tar entry")
            }
            let body = data.subdata(in: offset..<(offset + size))
            offset += ((size + 511) / 512) * 512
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
                if let url = safeURL(base, entryName), !entryName.hasSuffix("/") {
                    try write(body, to: url)
                    count += 1
                }
            default:
                longName = nil  // directories/links: parents auto-created
            }
        }
        return count
    }

    // MARK: - ZIP

    nonisolated private static func u16(_ d: Data, _ o: Int) -> Int {
        Int(d[o]) | Int(d[o + 1]) << 8
    }
    nonisolated private static func u32(_ d: Data, _ o: Int) -> Int64 {
        Int64(UInt32(d[o]) | UInt32(d[o + 1]) << 8
            | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24)
    }

    nonisolated private static func extractZip(data: Data, to base: URL,
                                               password: String?) throws -> Int {
        // Find End Of Central Directory (scan last 64 KiB + comment).
        var eocd: Int?
        let floor = max(0, data.count - 65_557)
        var i = data.count - 22
        while i >= floor {
            if u32(data, i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw ArchiveError.corrupt("zip directory") }
        var cursor = Int(u32(data, eocd + 16))
        let total = u16(data, eocd + 10)
        var count = 0
        for _ in 0..<total {
            guard cursor + 46 <= data.count, u32(data, cursor) == 0x0201_4b50
            else { throw ArchiveError.corrupt("zip entry") }
            let flags = u16(data, cursor + 8)
            let method = u16(data, cursor + 10)
            let modTime = u16(data, cursor + 12)
            let crc = u32(data, cursor + 16)
            var compSize = u32(data, cursor + 20)
            var rawSize = u32(data, cursor + 24)
            let nameLen = u16(data, cursor + 28)
            let extraLen = u16(data, cursor + 30)
            let commentLen = u16(data, cursor + 32)
            var localOffset = u32(data, cursor + 42)
            let nameStart = cursor + 46
            let name = String(
                bytes: data.subdata(in: nameStart..<(nameStart + nameLen)),
                encoding: .utf8) ?? "ملف"
            // ZIP64 extra field (0x0001): 8-byte sizes in order.
            var extra = nameStart + nameLen
            let extraEnd = extra + extraLen
            while extra + 4 <= extraEnd {
                let tag = u16(data, extra), len = u16(data, extra + 2)
                if tag == 0x0001 {
                    var p = extra + 4
                    func next64() -> Int64 {
                        defer { p += 8 }
                        var v: Int64 = 0
                        for k in 0..<8 { v |= Int64(data[p + k]) << (8 * k) }
                        return v
                    }
                    if rawSize == 0xFFFF_FFFF { rawSize = next64() }
                    if compSize == 0xFFFF_FFFF { compSize = next64() }
                    if localOffset == 0xFFFF_FFFF { localOffset = next64() }
                }
                if tag == 0x9901 {  // AES encryption marker
                    throw ArchiveError.unsupported("ZIP-AES")
                }
                extra += 4 + len
            }
            cursor = nameStart + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }
            // Local header: data follows its own name/extra lengths.
            let local = Int(localOffset)
            guard local + 30 <= data.count, u32(data, local) == 0x0403_4b50
            else { throw ArchiveError.corrupt("zip local header") }
            let dataStart = local + 30 + u16(data, local + 26) + u16(data, local + 28)
            guard dataStart + Int(compSize) <= data.count else {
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
            case 8: plain = try inflate(body, expectedSize: Int(rawSize))
            default: throw ArchiveError.unsupported("ZIP method \(method)")
            }
            if let url = safeURL(base, name) {
                try write(plain, to: url)
                count += 1
            }
        }
        return count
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

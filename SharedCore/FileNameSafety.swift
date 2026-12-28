import Foundation

/// Shared download / staging / archive name sanitizer.
enum FileNameSafety {
    static func sanitizedDownloadName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars: [UnicodeScalar] = []
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) { continue }
            if "/\\:?%*|\"<>".unicodeScalars.contains(scalar) {
                scalars.append("-")
            } else {
                scalars.append(scalar)
            }
        }
        var cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".."
            || cleaned.allSatisfy({ $0 == "." }) {
            return "ملف"
        }
        while cleaned.utf8.count > 180 {
            cleaned.removeLast()
        }
        return cleaned.isEmpty ? "ملف" : cleaned
    }

    /// Archive entries must not contain traversal, absolute roots, or
    /// empty / control-character components. Unlike download names,
    /// unsafe components are rejected rather than rewritten.
    static func archiveEntryComponents(_ entry: String) -> [String]? {
        if entry.hasPrefix("/") || entry.hasPrefix("\\") { return nil }
        if entry.utf8.count > 512 { return nil }
        var parts: [String] = []
        for raw in entry.split(separator: "/", omittingEmptySubsequences: false) {
            let part = String(raw)
            if part.isEmpty { continue }
            if part == "." || part == ".." { return nil }
            if part.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                return nil
            }
            if part.utf8.count > 180 { return nil }
            parts.append(part)
        }
        return parts.isEmpty ? nil : parts
    }

    static func pathIsInside(_ path: String, base: String) -> Bool {
        if path == base { return true }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix)
    }
}

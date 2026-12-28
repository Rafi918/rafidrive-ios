import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared numeric-host and URL policy for Drive, Control, and URL macros.
/// IPv4/IPv6 are parsed with `inet_pton` and classified with binary masks.
/// DNS names are never treated as numeric addresses.
enum EndpointValidator {
    static func isValidBaseURL(_ raw: String, allowLinkLocalHTTP: Bool = false) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        if scheme == "https" { return isPlausibleHost(host) }
        guard scheme == "http" else { return false }
        return isPrivateHost(host, allowLinkLocal: allowLinkLocalHTTP)
    }

    static func isAllowedServerURL(_ raw: String, allowLinkLocalHTTP: Bool = false) -> Bool {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, value.count <= 512,
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        if scheme == "https" { return isPlausibleHost(host) }
        guard scheme == "http" else { return false }
        return isPrivateHost(host, allowLinkLocal: allowLinkLocalHTTP)
    }

    /// True only for loopback, RFC1918, CGNAT, and (optionally) link-local
    /// numeric addresses, plus the literal name `localhost`.
    static func isPrivateHost(_ host: String, allowLinkLocal: Bool = false) -> Bool {
        let cleaned = stripBrackets(host).lowercased()
        if cleaned == "localhost" { return true }
        if let v4 = parseIPv4(cleaned) {
            return isPrivateIPv4(v4, allowLinkLocal: allowLinkLocal)
        }
        if let v6 = parseIPv6(cleaned) {
            return isPrivateIPv6(v6, allowLinkLocal: allowLinkLocal)
        }
        return false
    }

    static func isLinkLocalHost(_ host: String) -> Bool {
        let cleaned = stripBrackets(host).lowercased()
        if let v4 = parseIPv4(cleaned) {
            return (v4 & 0xFFFF_0000) == 0xA9FE_0000
        }
        if let v6 = parseIPv6(cleaned) {
            return v6.0 == 0xfe && (v6.1 & 0xc0) == 0x80
        }
        return false
    }

    static func isNumericHost(_ host: String) -> Bool {
        let cleaned = stripBrackets(host)
        return parseIPv4(cleaned) != nil || parseIPv6(cleaned) != nil
    }

    /// Reject hostnames that mix numeric IPv4-looking labels with extra text,
    /// and reject malformed numeric literals that `inet_pton` cannot parse.
    static func isPlausibleHost(_ host: String) -> Bool {
        let cleaned = stripBrackets(host)
        guard !cleaned.isEmpty, cleaned.count <= 253 else { return false }
        if parseIPv4(cleaned) != nil || parseIPv6(cleaned) != nil { return true }
        if looksLikeBrokenNumericHost(cleaned) { return false }
        return cleaned.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines) == nil
    }

    static func originsMatch(_ lhs: String, _ rhs: String) -> Bool {
        originIdentity(lhs) == originIdentity(rhs) && originIdentity(lhs) != nil
    }

    static func originIdentity(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(stripBrackets(host)):\(port)"
    }

    // MARK: - Parsing

    private static func stripBrackets(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("["), value.hasSuffix("]"), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if let zone = value.firstIndex(of: "%") {
            value = String(value[..<zone])
        }
        return value
    }

    private static func parseIPv4(_ host: String) -> UInt32? {
        var addr = in_addr()
        let ok = host.withCString { inet_pton(AF_INET, $0, &addr) }
        guard ok == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func parseIPv6(_ host: String) -> (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)? {
        var addr = in6_addr()
        let ok = host.withCString { inet_pton(AF_INET6, $0, &addr) }
        guard ok == 1 else { return nil }
        return withUnsafeBytes(of: addr) { raw in
            guard raw.count >= 16 else {
                return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            }
            return (raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                    raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15])
        }
    }

    private static func looksLikeBrokenNumericHost(_ host: String) -> Bool {
        if host.contains(":") {
            return parseIPv6(host) == nil
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let numericParts = parts.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        if numericParts.count >= 2 && numericParts.count != parts.count {
            return true
        }
        if parts.count == 4 && parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            return parseIPv4(host) == nil
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return parseIPv4(host) == nil
        }
        return false
    }

    private static func isPrivateIPv4(_ addr: UInt32, allowLinkLocal: Bool) -> Bool {
        if (addr & 0xFF00_0000) == 0x7F00_0000 { return true }          // 127/8
        if (addr & 0xFF00_0000) == 0x0A00_0000 { return true }          // 10/8
        if (addr & 0xFFF0_0000) == 0xAC10_0000 { return true }          // 172.16/12
        if (addr & 0xFFFF_0000) == 0xC0A8_0000 { return true }          // 192.168/16
        if (addr & 0xFFC0_0000) == 0x6440_0000 { return true }          // 100.64/10
        if (addr & 0xFFFF_0000) == 0xA9FE_0000 { return allowLinkLocal } // 169.254/16
        return false
    }

    private static func isPrivateIPv6(
        _ b: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8),
        allowLinkLocal: Bool
    ) -> Bool {
        let bytes = [b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7,
                     b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15]
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return allowLinkLocal }
        if (bytes[0] & 0xfe) == 0xfc { return true }
        return false
    }
}

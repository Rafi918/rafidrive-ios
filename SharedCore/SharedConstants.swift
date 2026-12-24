import Foundation

/// Single source of truth for identifiers shared by app + extensions.
/// If free signing rejects the App Group (already registered by another team),
/// change `appGroupID` here AND in the three .entitlements files, and change
/// the bundle IDs in project.yml. Nothing else hard-codes them.
enum SharedConstants {
    static let appGroupID = "group.me.devrafi.rafidrive"
    static let backgroundSessionID = "me.devrafi.rafidrive.background-upload"
    static let refreshTaskID = "me.devrafi.rafidrive.refresh"
    static let keychainService = "me.devrafi.rafidrive.credentials"

    /// Files at or below this size go through the one-shot endpoint.
    static let oneShotLimit: Int64 = 8 * 1024 * 1024
    /// Default chunk size; the server may override it in the init response.
    static let defaultChunkSize: Int64 = 8 * 1024 * 1024
    static let maxParallelChunks = 4

    /// LAN address of the Kali server. Tried first with a short timeout;
    /// the tunnel URL from Keychain is the fallback.
    static let lanBaseURL = "http://192.168.0.110:8787"

    static var groupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Inbox inside the App Group: every file to upload is copied here first,
    /// so the app, the Share Extension and background tasks all see it.
    static var inboxURL: URL? {
        guard let base = groupContainerURL else { return nil }
        let url = base.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var chunkTmpURL: URL? {
        guard let base = groupContainerURL else { return nil }
        let url = base.appendingPathComponent("Chunks", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }
}

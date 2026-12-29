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
    static let oneShotLimit: Int64 = TransferSupport.oneShotLimit
    /// Default chunk size; the server may override it in the init response.
    /// The live engine then lifts 8 MiB advertisements to 16 MiB because
    /// the current Kali server accepts `MAX_CHUNK_BYTES` of 16 MiB.
    static let defaultChunkSize: Int64 = 8 * 1024 * 1024
    /// Parallel chunk connections per host. LAN to Kali is HTTP/1.1, so
    /// 8 sockets fill the link better than the historical 4–6 without
    /// flooding the Kali `ThreadingHTTPServer`.
    static let maxParallelChunks = TransferSupport.connectionsPerHost

    /// LAN address of the Kali server. Tried first with a short timeout;
    /// the tunnel URL from Keychain is the fallback.
    static let lanBaseURL = "http://192.168.0.110:8787"

    static var groupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// True only when the App Group entitlement survived signing.
    /// Re-signing (e.g. free-signing tools) can strip it, making
    /// containerURL nil — the app must still work from its own sandbox.
    static var hasAppGroup: Bool { groupContainerURL != nil }

    /// Where queue/inbox/chunks live: the shared App Group container when
    /// available (app + Share Extension + widget see the same files),
    /// otherwise this process's own Documents folder. Never nil, so an
    /// import can never silently vanish just because the group is gone.
    static var storageBaseURL: URL {
        if let group = groupContainerURL { return group }
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let base = documents.appendingPathComponent("RafiDriveStorage", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Inbox inside the App Group: every file to upload is copied here first,
    /// so the app, the Share Extension and background tasks all see it.
    static var inboxURL: URL? {
        let url = storageBaseURL.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var chunkTmpURL: URL? {
        let url = storageBaseURL.appendingPathComponent("Chunks", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// URLs shared from Safari/other apps via the Share Extension,
    /// waiting for the app to enqueue them as background downloads.
    /// One URL per line; the app drains and clears it on foreground.
    static var pendingDownloadURLs: URL {
        storageBaseURL.appendingPathComponent("pending-download-urls.txt")
    }

    static var sharedDefaults: UserDefaults? {
        hasAppGroup ? UserDefaults(suiteName: appGroupID) : .standard
    }
}

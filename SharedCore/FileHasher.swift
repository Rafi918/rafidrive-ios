import CryptoKit
import Foundation

/// Streaming SHA-256 (1 MiB buffer, flat memory) — the dedup fingerprint.
/// Pattern borrowed from Immich/Nextcloud: hash locally, skip the upload
/// entirely if the content is already known.
enum FileHasher {
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // 4 MiB reads: a quarter of the syscalls/copies of 1 MiB, still
        // flat memory. Hashing gates the upload start, so it should be
        // as fast as the flash allows.
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Local registry of fingerprints already uploaded successfully.
/// Stored in the App Group so app + Share Extension share it.
/// This is the dedup source of truth when the server has no hash endpoint.
enum UploadedRegistry {
    struct Entry: Codable {
        var name: String
        var size: Int64
        var uploadedAt: Date
    }

    private static let maxEntries = 20_000

    private static var fileURL: URL? {
        let identity = KeychainStore.serverIdentity
        let safe = identity.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let name = "uploaded-hashes-\(String(safe).prefix(80)).json"
        return SharedConstants.storageBaseURL.appendingPathComponent(name)
    }

    // In-memory cache validated by (mtime, size) of the file. Without
    // it, every startUpload re-read and re-decoded the whole registry
    // (up to 20k entries) — with a bulk queue that is O(n^2) JSON work
    // on the main actor before any byte moves. The stat check keeps
    // the other process's writes (Share Extension) visible.
    private static let lock = NSLock()
    private static var cached: [String: Entry]?
    private static var cachedStamp: (mtime: Date, size: Int64)?

    static func contains(hash: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()[hash] != nil
    }

    static func record(hash: String, name: String, size: Int64) {
        lock.lock()
        defer { lock.unlock() }
        var entries = loadLocked()
        entries[hash] = Entry(name: name, size: size, uploadedAt: Date())
        if entries.count > maxEntries {
            let sorted = entries.sorted { $0.value.uploadedAt < $1.value.uploadedAt }
            for (key, _) in sorted.prefix(entries.count - maxEntries) {
                entries[key] = nil
            }
        }
        saveLocked(entries)
        cached = entries
        cachedStamp = stamp()
    }

    private static func stamp() -> (mtime: Date, size: Int64)? {
        guard let url = fileURL,
              let attributes = try? FileManager.default
                  .attributesOfItem(atPath: url.path),
              let mtime = attributes[.modificationDate] as? Date
        else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return (mtime, size)
    }

    /// Caller must hold `lock`.
    private static func loadLocked() -> [String: Entry] {
        let current = stamp()
        if let cached, let current, let cachedStamp,
           current.mtime == cachedStamp.mtime, current.size == cachedStamp.size {
            return cached
        }
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else {
            cached = [:]
            cachedStamp = current
            return [:]
        }
        cached = entries
        cachedStamp = current
        return entries
    }

    /// Caller must hold `lock`.
    private static func saveLocked(_ entries: [String: Entry]) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(entries) else { return }
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing,
                                       error: &coordinationError) { coordinatedURL in
            try? data.write(to: coordinatedURL, options: .atomic)
        }
    }
}

/// Auto-backup preferences + watermark, in App Group defaults so the
/// engine (Wi-Fi gate) and the app (observer) read the same values.
enum AutoBackupStore {
    private static var defaults: UserDefaults? { SharedConstants.sharedDefaults }

    static var isEnabled: Bool {
        get { defaults?.bool(forKey: "autoBackupEnabled") ?? false }
        set { defaults?.set(newValue, forKey: "autoBackupEnabled") }
    }

    static var wifiOnly: Bool {
        get { defaults?.bool(forKey: "autoBackupWifiOnly") ?? true }
        set { defaults?.set(newValue, forKey: "autoBackupWifiOnly") }
    }

    /// Auto-backup only while charging (battery-saver pattern).
    static var chargingOnly: Bool {
        get { defaults?.bool(forKey: "autoBackupChargingOnly") ?? false }
        set { defaults?.set(newValue, forKey: "autoBackupChargingOnly") }
    }

    /// Saver mode: auto-backup only at night (23:00–06:00 local).
    static var nightOnly: Bool {
        get { defaults?.bool(forKey: "saverNightOnly") ?? false }
        set { defaults?.set(newValue, forKey: "saverNightOnly") }
    }

    /// Saver mode: approximate upload cap in KB/s, 0 = unlimited.
    /// Enforced by single-chunk pacing in the engine.
    static var speedLimitKBps: Int {
        get { defaults?.integer(forKey: "saverSpeedLimitKBps") ?? 0 }
        set { defaults?.set(newValue, forKey: "saverSpeedLimitKBps") }
    }

    /// Face ID / Touch ID lock on app entry.
    static var biometricLock: Bool {
        get { defaults?.bool(forKey: "biometricLock") ?? false }
        set { defaults?.set(newValue, forKey: "biometricLock") }
    }

    /// Travel mode: auto-backup paused entirely (roaming safety);
    /// manual uploads still work.
    static var travelMode: Bool {
        get { defaults?.bool(forKey: "travelMode") ?? false }
        set { defaults?.set(newValue, forKey: "travelMode") }
    }

    /// Mirror-backup design toggle: second-account copy is prepared in
    /// settings but needs the owner's second account to activate —
    /// never invented. Stored intent only until then.
    static var mirrorPlanned: Bool {
        get { defaults?.bool(forKey: "mirrorPlanned") ?? false }
        set { defaults?.set(newValue, forKey: "mirrorPlanned") }
    }

    /// Assets created after this date are candidates for auto-backup.
    /// nil = never enabled; first enable sets it to "now" so the whole
    /// library is not uploaded by surprise (explicit "backup all" resets it).
    static var watermark: Date? {
        get {
            let value = defaults?.double(forKey: "autoBackupWatermark") ?? 0
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set {
            defaults?.set(newValue?.timeIntervalSince1970 ?? 0,
                          forKey: "autoBackupWatermark")
        }
    }
}

/// Per-asset auto-backup state. The watermark remains a scan cursor
/// for newly seen library items; completion is recorded only after
/// the server verifies the upload, so a failed or removed item is
/// retried on the next scan. Old installs have empty sets and keep
/// using the stored watermark, so the existing library is not
/// re-uploaded by surprise.
enum BackupAssetStore {
    struct State: Codable, Equatable {
        var pending: [String] = []
        var completed: [String] = []
        var manifests: [String: BackupManifest] = [:]

        init(pending: [String] = [], completed: [String] = [],
             manifests: [String: BackupManifest] = [:]) {
            self.pending = pending
            self.completed = completed
            self.manifests = manifests
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pending = try container.decodeIfPresent([String].self, forKey: .pending) ?? []
            completed = try container.decodeIfPresent([String].self, forKey: .completed) ?? []
            manifests = try container.decodeIfPresent(
                [String: BackupManifest].self, forKey: .manifests) ?? [:]
        }
    }

    private static let lock = NSLock()
    private static var cached: State?

    private static var fileURL: URL? {
        SharedConstants.storageBaseURL.appendingPathComponent("backup-assets.json")
    }

    static func isCompleted(_ assetID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Set(loadLocked().completed).contains(assetID)
    }

    static func isPending(_ assetID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Set(loadLocked().pending).contains(assetID)
    }

    static func pendingIDs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return loadLocked().pending
    }

    static func markPending(_ assetID: String) {
        guard !assetID.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var state = loadLocked()
        if !state.pending.contains(assetID) { state.pending.append(assetID) }
        state.completed.removeAll { $0 == assetID }
        saveLocked(state)
    }

    static func markCompleted(_ assetID: String) {
        guard !assetID.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var state = loadLocked()
        state.pending.removeAll { $0 == assetID }
        if !state.completed.contains(assetID) { state.completed.append(assetID) }
        saveLocked(state)
    }

    static func recordExpected(assetID: String, resourceIDs: Set<String>) {
        guard !assetID.isEmpty, !resourceIDs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var state = loadLocked()
        var manifest = state.manifests[assetID]
            ?? BackupManifest(assetID: assetID, expectedResources: [], verifiedResources: [])
        manifest.expectedResources.formUnion(resourceIDs)
        state.manifests[assetID] = manifest
        saveLocked(state)
    }

    static func markVerified(assetID: String, resourceID: String) {
        lock.lock(); defer { lock.unlock() }
        var state = loadLocked()
        var manifest = state.manifests[assetID]
            ?? BackupManifest(assetID: assetID, expectedResources: [resourceID],
                              verifiedResources: [])
        manifest.markVerified(resourceID)
        state.manifests[assetID] = manifest
        saveLocked(state)
    }

    static func markResourcePending(assetID: String, resourceID: String) {
        lock.lock(); defer { lock.unlock() }
        var state = loadLocked()
        guard var manifest = state.manifests[assetID] else { return }
        manifest.markPending(resourceID)
        state.manifests[assetID] = manifest
        state.completed.removeAll { $0 == assetID }
        if !state.pending.contains(assetID) { state.pending.append(assetID) }
        saveLocked(state)
    }

    static func isManifestComplete(_ assetID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let state = loadLocked()
        if let manifest = state.manifests[assetID] {
            return manifest.isComplete
        }
        return false
    }

    /// Scan decision for one library asset. Pure so tests can cover
    /// retry-after-remove without PhotoKit.
    static func shouldEnqueue(assetID: String, completed: Set<String>,
                              pending: Set<String>, queuedAssetIDs: Set<String>) -> Bool {
        if completed.contains(assetID) { return false }
        if queuedAssetIDs.contains(assetID) { return false }
        // New asset, or pending after a failed/removed upload: enqueue.
        if pending.contains(assetID) { return true }
        return true
    }

    private static func loadLocked() -> State {
        // Always re-read so a sibling process cannot leave this cache stale.
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data)
        else {
            cached = State()
            return State()
        }
        cached = state
        return state
    }

    private static func saveLocked(_ state: State) {
        cached = state
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(state) else { return }
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing,
                                       error: &coordinationError) { coordinatedURL in
            try? data.write(to: coordinatedURL, options: .atomic)
        }
    }
}


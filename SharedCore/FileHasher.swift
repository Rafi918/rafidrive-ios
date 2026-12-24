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
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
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
        SharedConstants.storageBaseURL.appendingPathComponent("uploaded-hashes.json")
    }

    static func contains(hash: String) -> Bool {
        load()[hash] != nil
    }

    static func record(hash: String, name: String, size: Int64) {
        var entries = load()
        entries[hash] = Entry(name: name, size: size, uploadedAt: Date())
        if entries.count > maxEntries {
            let sorted = entries.sorted { $0.value.uploadedAt < $1.value.uploadedAt }
            for (key, _) in sorted.prefix(entries.count - maxEntries) {
                entries[key] = nil
            }
        }
        save(entries)
    }

    private static func load() -> [String: Entry] {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return entries
    }

    private static func save(_ entries: [String: Entry]) {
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

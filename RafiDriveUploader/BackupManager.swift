import Combine
import Foundation
import Photos

/// Auto-backup of new library assets (iCloud Photos / Google Photos /
/// Immich pattern), adapted to a personal server:
///
/// - Off by default. First enable sets the watermark to "now" — the whole
///   library is never uploaded by surprise; "backup all" is explicit.
/// - PHPhotoLibraryChangeObserver catches new assets while the app lives;
///   the BGAppRefreshTask catches them after the app has been away.
/// - Exported files go through the same queue/engine, so dedup (SHA-256
///   registry), chunking, background transfer and the Wi-Fi-only gate all
///   apply. The watermark + hash registry are double protection against
///   re-uploading the same asset.
@MainActor
final class BackupManager: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    static let shared = BackupManager()

    @Published private(set) var isEnabled = AutoBackupStore.isEnabled
    @Published private(set) var wifiOnly = AutoBackupStore.wifiOnly
    @Published private(set) var statusText = ""
    @Published private(set) var isScanning = false

    private var isObserving = false
    private static let batchLimit = 200

    private override init() { super.init() }

    /// Call on app launch / foreground.
    func startIfEnabled() {
        guard isEnabled else { return }
        registerObserver()
        Task { await scan() }
    }

    func setEnabled(_ enabled: Bool) async {
        if enabled {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else {
                statusText = "لا إذن للصور"
                return
            }
            if AutoBackupStore.watermark == nil {
                AutoBackupStore.watermark = Date()
            }
            AutoBackupStore.isEnabled = true
            isEnabled = true
            registerObserver()
            await scan()
        } else {
            AutoBackupStore.isEnabled = false
            isEnabled = false
            if isObserving {
                PHPhotoLibrary.shared().unregisterChangeObserver(self)
                isObserving = false
            }
            statusText = ""
        }
    }

    func setWiFiOnly(_ value: Bool) {
        AutoBackupStore.wifiOnly = value
        wifiOnly = value
        UploadEngine.shared.resumeQueue()
    }

    /// Explicit full-library backup: rewind the watermark and scan.
    /// Dedup skips everything already uploaded, so this is safe to repeat.
    func backupAll() async {
        if !isEnabled { await setEnabled(true) }
        guard isEnabled else { return }
        AutoBackupStore.watermark = Date(timeIntervalSince1970: 0)
        await scan()
    }

    func scanIfEnabled() async {
        guard isEnabled else { return }
        registerObserver()
        await scan()
    }

    // MARK: - Scanning

    func scan() async {
        guard isEnabled, !isScanning else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            statusText = "لا إذن للصور"
            return
        }
        isScanning = true
        defer { isScanning = false }

        let watermark = AutoBackupStore.watermark ?? Date()
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "creationDate > %@ AND (mediaType == %d OR mediaType == %d)",
            watermark as NSDate,
            PHAssetMediaType.image.rawValue,
            PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.fetchLimit = Self.batchLimit
        let assets = PHAsset.fetchAssets(with: options)

        var enqueued = 0
        var stoppedOnFailure = false
        var ordered: [PHAsset] = []
        assets.enumerateObjects { asset, _, _ in ordered.append(asset) }

        for asset in ordered {
            do {
                var items = try await export(asset: asset)
                for index in items.indices { items[index].isAutoBackup = true }
                UploadEngine.shared.enqueue(items)
                enqueued += items.count
                if let created = asset.creationDate {
                    AutoBackupStore.watermark = created
                }
            } catch {
                // Stop at the first failure so the watermark never jumps
                // over an asset that was not enqueued; next scan retries it.
                stoppedOnFailure = true
                break
            }
        }

        if stoppedOnFailure {
            statusText = "توقف النسخ عند ملف — سيُعاد لاحقاً"
        } else if enqueued > 0 {
            statusText = "أُضيف \(enqueued) للقائمة"
        } else {
            statusText = "لا جديد"
        }
    }

    /// Export an asset's primary resource (edited version when present)
    /// plus the paired video of a Live Photo, into the shared inbox.
    /// iCloud-only assets are downloaded by PhotoKit (network allowed).
    private func export(asset: PHAsset) async throws -> [UploadItem] {
        let resources = PHAssetResource.assetResources(for: asset)
        var chosen: [PHAssetResource] = []
        if let edited = resources.first(where: { $0.type == .fullSizePhoto }) {
            chosen.append(edited)
        } else if let photo = resources.first(where: { $0.type == .photo }) {
            chosen.append(photo)
        }
        if let editedVideo = resources.first(where: { $0.type == .fullSizeVideo }) {
            chosen.append(editedVideo)
        } else if let video = resources.first(where: { $0.type == .video }) {
            chosen.append(video)
        }
        if let paired = resources.first(where: { $0.type == .pairedVideo }) {
            chosen.append(paired)
        }
        guard !chosen.isEmpty else { return [] }

        var items: [UploadItem] = []
        for resource in chosen {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(resource.originalFilename)
            try FileManager.default.createDirectory(
                at: tempURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await write(resource: resource, to: tempURL)
            let item = try QueueStore.importFile(
                from: tempURL, folder: KeychainStore.folder,
                suggestedName: resource.originalFilename)
            try? FileManager.default.removeItem(at: tempURL)
            items.append(item)
        }
        return items
    }

    private func write(resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource, toFile: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func registerObserver() {
        guard !isObserving else { return }
        PHPhotoLibrary.shared().register(self)
        isObserving = true
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // Small debounce: bursts (e.g. importing 50 photos) scan once.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await BackupManager.shared.scan()
        }
    }
}

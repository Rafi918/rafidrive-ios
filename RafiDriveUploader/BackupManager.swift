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
    private var scanAgain = false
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
        guard isEnabled else { return }
        if isScanning {
            // A change arrived mid-scan: remember it instead of
            // dropping it until the next change / BG refresh.
            scanAgain = true
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            statusText = "لا إذن للصور"
            return
        }
        isScanning = true
        defer {
            isScanning = false
            if scanAgain {
                scanAgain = false
                Task { await scan() }
            }
        }

        let watermark = AutoBackupStore.watermark ?? Date()
        var queuedAssetIDs = Set(
            UploadEngine.shared.items.compactMap(\.sourceAssetID))

        var enqueued = 0
        var stoppedOnFailure = false
        var hitBatchLimit = false
        var lastConsideredDate: Date?

        // Retry assets that were queued earlier but are no longer in
        // the upload queue and were never verified. The watermark
        // alone cannot see them once it has moved forward.
        let pendingIDs = BackupAssetStore.pendingIDs()
        var retryAssets: [PHAsset] = []
        if !pendingIDs.isEmpty {
            let pendingRetry = PHAsset.fetchAssets(
                withLocalIdentifiers: pendingIDs, options: nil)
            pendingRetry.enumerateObjects { asset, _, _ in retryAssets.append(asset) }
        }
        for asset in retryAssets {
            if enqueued >= Self.batchLimit {
                hitBatchLimit = true
                break
            }
            guard shouldEnqueue(asset.localIdentifier, queued: queuedAssetIDs)
            else { continue }
            do {
                try await enqueueBackup(asset: asset)
                queuedAssetIDs.insert(asset.localIdentifier)
                enqueued += 1
            } catch {
                stoppedOnFailure = true
                break
            }
        }

        if !stoppedOnFailure && !hitBatchLimit {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(creationDate > %@ OR modificationDate > %@) AND (mediaType == %d OR mediaType == %d)",
                watermark as NSDate, watermark as NSDate,
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            var ordered: [PHAsset] = []
            assets.enumerateObjects { asset, _, _ in ordered.append(asset) }

            for asset in ordered {
                lastConsideredDate = asset.creationDate ?? lastConsideredDate
                guard shouldEnqueue(asset.localIdentifier, queued: queuedAssetIDs)
                else { continue }
                if enqueued >= Self.batchLimit {
                    hitBatchLimit = true
                    break
                }
                do {
                    try await enqueueBackup(asset: asset)
                    queuedAssetIDs.insert(asset.localIdentifier)
                    enqueued += 1
                } catch {
                    // Stop at the first failure so a later scan retries
                    // this asset; the watermark stays put until the
                    // batch is fully considered.
                    stoppedOnFailure = true
                    break
                }
            }

            // Advance the watermark only after every asset in this
            // window has been considered, and never merely because an
            // item was queued. Per-asset pending/completed state is
            // what decides retries.
            if !stoppedOnFailure && !hitBatchLimit, let lastConsideredDate {
                AutoBackupStore.watermark = lastConsideredDate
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

    private func shouldEnqueue(_ assetID: String, queued: Set<String>) -> Bool {
        BackupAssetStore.shouldEnqueue(
            assetID: assetID,
            completed: BackupAssetStore.isCompleted(assetID) ? [assetID] : [],
            pending: BackupAssetStore.isPending(assetID) ? [assetID] : [],
            queuedAssetIDs: queued)
    }

    private func enqueueBackup(asset: PHAsset) async throws {
        var items = try await export(asset: asset)
        for index in items.indices {
            items[index].isAutoBackup = true
            items[index].sourceAssetID = asset.localIdentifier
        }
        BackupAssetStore.markPending(asset.localIdentifier)
        BackupAssetStore.recordExpected(
            assetID: asset.localIdentifier,
            resourceIDs: Set(items.map(\.id.uuidString)))
        UploadEngine.shared.enqueue(items)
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
        if let editedPaired = resources.first(where: { $0.type == .fullSizePairedVideo }) {
            chosen.append(editedPaired)
        } else if let paired = resources.first(where: { $0.type == .pairedVideo }) {
            chosen.append(paired)
        }
        // No usable resource: fail loudly so the watermark does not
        // advance past an asset that was never enqueued.
        guard !chosen.isEmpty else { throw ExportError.noResource }

        var items: [UploadItem] = []
        do {
            for resource in chosen {
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                let tempURL = tempDir
                    .appendingPathComponent(
                        FileNameSafety.sanitizedDownloadName(resource.originalFilename))
                defer { try? FileManager.default.removeItem(at: tempDir) }
                try FileManager.default.createDirectory(
                    at: tempDir, withIntermediateDirectories: true)
                try await write(resource: resource, to: tempURL)
                let item = try QueueStore.importFile(
                    from: tempURL, folder: KeychainStore.folder,
                    suggestedName: resource.originalFilename)
                items.append(item)
            }
        } catch {
            // Roll back partial imports: an orphan inbox file with no
            // queue item would leak and never upload.
            for item in items {
                if let url = item.localURL {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            throw error
        }
        return items
    }

    enum ExportError: Error { case noResource }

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
            try? await Task.sleep(for: .seconds(2))
            await BackupManager.shared.scan()
        }
    }
}

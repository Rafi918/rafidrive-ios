import Foundation

/// Queue persistence in the App Group container. Writes are atomic and
/// coordinated, because the app and the Share Extension may write at the
/// same moment.
enum QueueStore {
    private static var fileURL: URL? {
        SharedConstants.storageBaseURL.appendingPathComponent("queue.json")
    }

    /// IDs this process has already loaded or written. Used during
    /// read-merge-write so a deletion is not resurrected, while items
    /// the other process added (never seen here) are kept.
    private static let stateLock = NSLock()
    private static var knownIDs: Set<UUID> = []

    static func load() -> [UploadItem] {
        guard let url = fileURL else { return [] }
        var items: [UploadItem] = []
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [],
                                       error: &coordinationError) { coordinatedURL in
            items = decodeQueue(at: coordinatedURL)
        }
        if coordinationError != nil {
            items = decodeQueue(at: url)
        }
        remember(ids: items.map(\.id), replacing: false)
        return items
    }

    /// Persist `items` with an atomic read-merge-write inside the
    /// existing file-coordination block. The in-memory list wins for
    /// IDs this process owns; items the other process appended since
    /// our last load/save are kept instead of being overwritten.
    @discardableResult
    static func save(_ items: [UploadItem]) -> [UploadItem] {
        (try? saveThrowing(items)) ?? items
    }

    @discardableResult
    static func saveThrowing(_ items: [UploadItem]) throws -> [UploadItem] {
        guard let url = fileURL else { return items }
        var merged = items
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing,
                                       error: &coordinationError) { coordinatedURL in
            let disk = decodeQueue(at: coordinatedURL)
            stateLock.lock()
            let known = knownIDs
            stateLock.unlock()
            merged = merge(disk: disk, incoming: items, knownIDs: known)
            do {
                let data = try JSONEncoder().encode(merged)
                try data.write(to: coordinatedURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        remember(ids: merged.map(\.id), replacing: true)
        return merged
    }

    /// Merge rule used by `save`. Kept internal so unit tests can
    /// lock the cross-process cases without touching the App Group.
    ///
    /// - Incoming items replace disk items with the same id.
    /// - Disk items this writer has never seen are kept (the other
    ///   process added them).
    /// - Disk items this writer previously knew but omitted are
    ///   treated as deletions and dropped.
    static func merge(disk: [UploadItem], incoming: [UploadItem],
                      knownIDs: Set<UUID>) -> [UploadItem] {
        let incomingIDs = Set(incoming.map(\.id))
        var merged = incoming
        for item in disk where !incomingIDs.contains(item.id)
            && !knownIDs.contains(item.id) {
            merged.append(item)
        }
        return merged
    }

    /// Copy a file into the shared Inbox (streaming copy, safe for large
    /// videos) and return the queue item for it. The destination name is
    /// prefixed with a UUID so two files with the same name never collide;
    /// the original name is kept in `item.name` for the server.
    static func importFile(from sourceURL: URL, folder: String,
                           suggestedName: String? = nil) throws -> UploadItem {
        guard let inbox = SharedConstants.inboxURL else {
            throw ImportError.noStorage
        }
        let originalName = suggestedName ?? sourceURL.lastPathComponent
        // A suggested name may contain path separators ("../x" from a
        // share provider): keep only the final component so the copy
        // can never land outside the Inbox.
        let leaf = (originalName as NSString).lastPathComponent
        let safeName = FileNameSafety.sanitizedDownloadName(
            leaf.isEmpty || leaf == "." || leaf == ".." ? "file" : leaf)
        let storedName = "\(UUID().uuidString)-\(safeName)"
        let destination = inbox.appendingPathComponent(storedName)

        let needsScope = sourceURL.startAccessingSecurityScopedResource()
        defer { if needsScope { sourceURL.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            // No partial orphan left in the Inbox on disk-full etc.
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return UploadItem(name: safeName, folder: folder, size: size,
                          inboxFileName: storedName)
    }

    enum ImportError: LocalizedError {
        case noStorage
        var errorDescription: String? {
            "تعذّر الوصول لمجلد التخزين داخل التطبيق."
        }
    }

    private static func decodeQueue(at url: URL) -> [UploadItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        if let items = try? JSONDecoder().decode([UploadItem].self, from: data) {
            return items
        }
        // Corrupt / schema-incompatible queue: preserve it for manual
        // recovery instead of returning [] and letting the next save
        // silently overwrite every queued upload.
        if !data.isEmpty {
            // Move after the coordinated read returns so a reader
            // never relocates the live queue file mid-coordination.
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("queue-corrupt-\(stamp).json")
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.moveItem(at: url, to: backup)
            }
        }
        return []
    }

    private static func remember(ids: [UUID], replacing: Bool) {
        stateLock.lock()
        if replacing {
            knownIDs = Set(ids)
        } else {
            knownIDs.formUnion(ids)
        }
        stateLock.unlock()
    }
}

/// Snapshot the widget reads. Written by the engine, read by the widget —
/// the widget never touches the queue file itself.
enum WidgetSnapshot {
    static func write(progress: Double, done: Int, total: Int, currentName: String,
                      lastDoneName: String = "", statusText: String = "") {
        guard let defaults = SharedConstants.sharedDefaults else { return }
        defaults.set(progress, forKey: "snapshotProgress")
        defaults.set(done, forKey: "snapshotDone")
        defaults.set(total, forKey: "snapshotTotal")
        defaults.set(currentName, forKey: "snapshotName")
        if !lastDoneName.isEmpty {
            defaults.set(lastDoneName, forKey: "snapshotLastDone")
        }
        defaults.set(statusText, forKey: "snapshotStatus")
        defaults.set(Date().timeIntervalSince1970, forKey: "snapshotUpdated")
    }

    static func read() -> (progress: Double, done: Int, total: Int, name: String,
                           lastDone: String, status: String) {
        guard let defaults = SharedConstants.sharedDefaults else {
            return (0, 0, 0, "", "", "")
        }
        return (defaults.double(forKey: "snapshotProgress"),
                defaults.integer(forKey: "snapshotDone"),
                defaults.integer(forKey: "snapshotTotal"),
                defaults.string(forKey: "snapshotName") ?? "",
                defaults.string(forKey: "snapshotLastDone") ?? "",
                defaults.string(forKey: "snapshotStatus") ?? "")
    }
}

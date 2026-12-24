import Foundation

/// Queue persistence in the App Group container. Writes are atomic and
/// coordinated, because the app and the Share Extension may write at the
/// same moment.
enum QueueStore {
    private static var fileURL: URL? {
        SharedConstants.storageBaseURL.appendingPathComponent("queue.json")
    }

    static func load() -> [UploadItem] {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else { return [] }
        if let items = try? JSONDecoder().decode([UploadItem].self,
                                                  from: data) {
            return items
        }
        // Corrupt / schema-incompatible queue: preserve it for manual
        // recovery instead of returning [] and letting the next save
        // silently overwrite every queued upload.
        if !data.isEmpty {
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("queue-corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: url, to: backup)
        }
        return []
    }

    static func save(_ items: [UploadItem]) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(items) else { return }
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing,
                                       error: &coordinationError) { coordinatedURL in
            try? data.write(to: coordinatedURL, options: .atomic)
        }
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
        let safeName = leaf.isEmpty || leaf == "." || leaf == ".."
            ? "file" : leaf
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

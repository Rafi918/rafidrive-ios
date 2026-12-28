import Foundation

/// Client-side confirmation that the vault actually stored a file.
/// When a content hash exists, only a positive hash lookup may confirm.
/// Filename/size/folder matches are never enough to delete staged bytes.
enum UploadVerification {
    static func isConfirmed(hash: String?, existsOnServer: Bool,
                            files: [(name: String, folder: String, size: Int64, verified: Bool)],
                            itemName: String, itemFolder: String, itemSize: Int64) -> Bool {
        if let hash, !hash.isEmpty {
            return existsOnServer
        }
        return files.contains { file in
            file.verified
                && file.size == itemSize
                && file.name == itemName
                && (itemFolder.isEmpty || file.folder == itemFolder)
        }
    }
}

/// Live Photo / multi-resource backup completion. Removing one component
/// returns that resource to pending; the asset is complete only when every
/// expected resource is verified.
struct BackupManifest: Codable, Equatable {
    var assetID: String
    var expectedResources: Set<String>
    var verifiedResources: Set<String>

    var isComplete: Bool {
        !expectedResources.isEmpty && expectedResources.isSubset(of: verifiedResources)
    }

    mutating func markVerified(_ resourceID: String) {
        verifiedResources.insert(resourceID)
    }

    mutating func markPending(_ resourceID: String) {
        verifiedResources.remove(resourceID)
        expectedResources.insert(resourceID)
    }
}

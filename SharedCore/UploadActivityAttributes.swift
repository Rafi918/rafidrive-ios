import ActivityKit
import Foundation

/// Live Activity / Dynamic Island model. Lives in SharedCore because both
/// the app (starts/updates it) and the widget extension (renders it) need
/// the exact same type.
struct UploadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Overall queue progress, 0...1.
        var progress: Double
        var currentName: String
        var doneCount: Int
        var totalCount: Int
        var bytesText: String
        /// Live speed, e.g. "2.4 MB/ث" — empty when idle.
        var speedText: String = ""
    }
}

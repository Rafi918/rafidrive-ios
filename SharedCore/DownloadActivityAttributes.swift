import ActivityKit
import Foundation

/// Live Activity / Dynamic Island model for downloads. Lives in
/// SharedCore because both the app (starts/updates it) and the widget
/// extension (renders it) need the exact same type. Updates are
/// throttled in DownloadEngine (≥5 s apart, percent-change only) so
/// the island never costs battery or heat.
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Overall active-download progress, 0...1.
        var progress: Double
        var currentName: String
        var activeCount: Int
        var bytesText: String
        /// Live speed, e.g. "3.1 MB/ث" — empty when idle/waiting.
        var speedText: String = ""
        /// True while paused by a network drop, waiting to resume.
        var waitingForNetwork: Bool = false
    }
}

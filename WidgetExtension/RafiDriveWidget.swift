import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@main
struct RafiDriveWidgetBundle: WidgetBundle {
    var body: some Widget {
        RafiDriveWidget()
        UploadLiveActivity()
        DownloadLiveActivity()
    }
}

// MARK: - Home / Lock Screen widget

struct UploadEntry: TimelineEntry {
    let date: Date
    let progress: Double
    let done: Int
    let total: Int
    let name: String
    var lastDone: String = ""
    var status: String = ""
}

struct UploadProvider: TimelineProvider {
    func placeholder(in context: Context) -> UploadEntry {
        UploadEntry(date: Date(), progress: 0.4, done: 2, total: 5, name: "IMG_0001.HEIC")
    }

    func getSnapshot(in context: Context, completion: @escaping (UploadEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UploadEntry>) -> Void) {
        // The engine reloads timelines on progress changes; this policy is
        // only a safety net so the widget never shows stale data for long.
        let entry = currentEntry()
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private func currentEntry() -> UploadEntry {
        let snapshot = WidgetSnapshot.read()
        return UploadEntry(date: Date(), progress: snapshot.progress,
                           done: snapshot.done, total: snapshot.total, name: snapshot.name,
                           lastDone: snapshot.lastDone, status: snapshot.status)
    }
}

struct RafiDriveWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RafiDriveWidget", provider: UploadProvider()) { entry in
            UploadWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .environment(\.layoutDirection, .rightToLeft)
        }
        .configurationDisplayName("RafiDrive")
        .description("تقدم الرفع")
        .supportedFamilies([.systemSmall, .systemMedium,
                            .accessoryCircular, .accessoryRectangular])
    }
}

struct UploadWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: UploadEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: entry.progress) {
                Image(systemName: "arrow.up")
            } currentValueLabel: {
                Text("\(Int(entry.progress * 100))")
                    .font(.caption2.monospacedDigit())
            }
            .gaugeStyle(.accessoryCircular)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("RafiDrive", systemImage: "arrow.up.circle.fill")
                    .font(.headline)
                Text(entry.total == 0 ? "لا رفع جارٍ"
                     : "\(entry.done)/\(entry.total) · \(Int(entry.progress * 100))٪")
                    .font(.caption)
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "arrow.up.circle.fill")
                        .foregroundStyle(LinearGradient.rafiGradient)
                    Text("RafiDrive").font(.headline)
                    Spacer()
                    Text("\(Int(entry.progress * 100))٪")
                        .font(.headline.monospacedDigit())
                }
                ProgressView(value: entry.progress)
                    .tint(Color.rafiAccent)
                Text(entry.total == 0 ? "لا رفع جارٍ"
                     : "\(entry.done)/\(entry.total) ملف")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !entry.status.isEmpty {
                    Text(entry.status)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.rafiAccent)
                }
                if family == .systemMedium, !entry.name.isEmpty {
                    Text(entry.name)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if family == .systemMedium, entry.name.isEmpty, !entry.lastDone.isEmpty {
                    Label(entry.lastDone, systemImage: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }
}

// MARK: - Live Activity + Dynamic Island

struct UploadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: UploadActivityAttributes.self) { context in
            // Lock Screen / StandBy
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(LinearGradient.rafiGradient)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(context.state.currentName.isEmpty
                             ? "RafiDrive" : context.state.currentName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(Int(context.state.progress * 100))٪")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                    }
                    ProgressView(value: context.state.progress)
                        .tint(Color.rafiAccent)
                    Text("\(context.state.doneCount)/\(context.state.totalCount) · \(context.state.bytesText)"
                         + (context.state.speedText.isEmpty ? "" : " · \(context.state.speedText)"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .environment(\.layoutDirection, .rightToLeft)
            .activityBackgroundTint(Color(.systemBackground).opacity(0.85))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "arrow.up.circle.fill")
                        .foregroundStyle(Color.rafiAccent)
                        .font(.title3)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(context.state.progress * 100))٪")
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.currentName)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        ProgressView(value: context.state.progress)
                            .tint(Color.rafiAccent)
                        Text("\(context.state.doneCount)/\(context.state.totalCount) · \(context.state.bytesText)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(Color.rafiAccent)
            } compactTrailing: {
                Text("\(Int(context.state.progress * 100))٪")
                    .font(.caption.monospacedDigit())
            } minimal: {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(Color.rafiAccent)
            }
        }
    }
}


// MARK: - Download Live Activity + Dynamic Island

struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(LinearGradient.rafiGradient)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(context.state.currentName.isEmpty
                             ? "RafiDrive" : context.state.currentName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(Int(context.state.progress * 100))٪")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                    }
                    ProgressView(value: context.state.progress)
                        .tint(Color.rafiAccent)
                    Text(context.state.waitingForNetwork
                         ? "ينتظر رجوع النت…"
                         : "\(context.state.bytesText)"
                           + (context.state.speedText.isEmpty
                              ? "" : " · \(context.state.speedText)"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .environment(\.layoutDirection, .rightToLeft)
            .activityBackgroundTint(Color(.systemBackground).opacity(0.85))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.rafiAccent)
                        .font(.title3)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(context.state.progress * 100))٪")
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.currentName)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        ProgressView(value: context.state.progress)
                            .tint(Color.rafiAccent)
                        Text(context.state.waitingForNetwork
                             ? "ينتظر رجوع النت…"
                             : "\(context.state.bytesText)"
                               + (context.state.speedText.isEmpty
                                  ? "" : " · \(context.state.speedText)"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.rafiAccent)
            } compactTrailing: {
                Text("\(Int(context.state.progress * 100))٪")
                    .font(.caption.monospacedDigit())
            } minimal: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.rafiAccent)
            }
        }
    }
}

import SwiftUI
import UIKit
import Vision

/// On-device intelligence over gallery thumbnails — nothing leaves the
/// phone: content classification for search (VNClassifyImageRequest)
/// and face grouping for People (face detection + image feature-print
/// similarity clustering). Conservative Vision APIs only.
@MainActor
final class ContentTags: ObservableObject {
    static let shared = ContentTags()
    @Published private(set) var tagsByID: [Int: [String]] = [:]
    private var classifying = false

    func tags(for id: Int) -> [String] { tagsByID[id] ?? [] }

    /// Classify up to 120 not-yet-tagged photo thumbs in the background.
    func classify(files: [APIClient.RemoteFile], base: String, token: String) {
        guard !classifying else { return }
        let pending = files.filter { $0.thumb && tagsByID[$0.id] == nil }
            .prefix(120)
        guard !pending.isEmpty else { return }
        classifying = true
        Task {
            // Thumbs come through the shared cache (the grid usually
            // fetched them already) and Vision runs 4-wide instead of
            // strictly serially.
            var index = 0
            while index < pending.count {
                let batch = Array(pending[index..<min(index + 4, pending.count)])
                index += batch.count
                let results = await withTaskGroup(
                    of: (Int, [String]).self) { group in
                    for file in batch {
                        group.addTask {
                            guard let image = await APIClient.thumbImage(
                                base: base, token: token, file: file,
                                maxPixel: 800, priority: .utility),
                                  let cgImage = image.cgImage
                            else { return (file.id, []) }
                            return (file.id, await Self.classify(cgImage: cgImage))
                        }
                    }
                    var collected: [(Int, [String])] = []
                    for await result in group { collected.append(result) }
                    return collected
                }
                for (id, tags) in results where !tags.isEmpty {
                    tagsByID[id] = tags
                }
            }
            classifying = false
        }
    }

    nonisolated private static func classify(cgImage: CGImage) async -> [String] {
        await withCheckedContinuation { continuation in
            let request = VNClassifyImageRequest { request, _ in
                let observations = (request.results as? [VNClassificationObservation]) ?? []
                let tags = observations
                    .filter { $0.confidence > 0.25 }
                    .prefix(6)
                    .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
                continuation.resume(returning: Array(tags))
            }
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(returning: [])
            }
        }
    }
}

// MARK: - People (face grouping)

struct PersonGroup: Identifiable {
    let id = UUID()
    var files: [APIClient.RemoteFile]
}

struct PeopleView: View {
    let files: [APIClient.RemoteFile]
    let base: String
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [PersonGroup] = []
    @State private var scanning = true
    @State private var selected: APIClient.RemoteFile?

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 3)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if scanning {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("يفحص الوجوه على الجهاز…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 60)
                } else if groups.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.2.slash")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("لا وجوه واضحة بعد")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 60)
                } else {
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("شخص \(index + 1) · \(group.files.count) صورة")
                                    .font(.headline)
                                    .padding(.horizontal, 16)
                                LazyVGrid(columns: columns, spacing: 3) {
                                    ForEach(group.files) { file in
                                        GalleryCell(file: file, base: base,
                                                    checked: false, selecting: false)
                                            .onTapGesture { selected = file }
                                    }
                                }
                                .padding(.horizontal, 3)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .navigationTitle("أشخاص")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("إغلاق") { dismiss() }
                }
            }
            .sheet(item: $selected) { file in
                GalleryDetailView(file: file, base: base) {}
            }
            .task { await scan() }
        }
    }

    /// Detect faces in thumbs, then cluster by feature-print distance.
    /// Approximate grouping (no identity model) — good enough to browse.
    private func scan() async {
        guard let token = KeychainStore.appToken else {
            scanning = false
            return
        }
        let candidates = Array(files.filter({ $0.thumb }).prefix(200))
        APIClient.prefetchThumbs(base: base, token: token, files: candidates)
        var prints: [(file: APIClient.RemoteFile, print: VNFeaturePrintObservation)] = []
        for file in candidates {
            guard let image = await APIClient.thumbImage(
                base: base, token: token, file: file,
                maxPixel: 800, priority: .utility),
                  let cgImage = image.cgImage else { continue }
            if let print = await Self.faceFeaturePrint(cgImage: cgImage) {
                prints.append((file, print))
            }
        }
        var clustered: [PersonGroup] = []
        var representatives: [VNFeaturePrintObservation] = []
        for entry in prints {
            var placed = false
            for index in representatives.indices {
                var distance: Float = 0
                do {
                    try entry.print.computeDistance(&distance,
                                                    to: representatives[index])
                } catch {
                    continue
                }
                if distance < 0.9 {
                    clustered[index].files.append(entry.file)
                    placed = true
                    break
                }
            }
            if !placed {
                representatives.append(entry.print)
                clustered.append(PersonGroup(files: [entry.file]))
            }
        }
        groups = clustered.sorted { $0.files.count > $1.files.count }
        scanning = false
    }

    nonisolated private static func faceFeaturePrint(
        cgImage: CGImage) async -> VNFeaturePrintObservation? {
        await withCheckedContinuation { continuation in
            let faceRequest = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([faceRequest])
            } catch {
                continuation.resume(returning: nil)
                return
            }
            guard let face = (faceRequest.results ?? []).first else {
                continuation.resume(returning: nil)
                return
            }
            // Crop to the face (with margin) before the feature print so
            // similarity is about the person, not the background.
            let box = face.boundingBox
            let width = CGFloat(cgImage.width)
            let height = CGFloat(cgImage.height)
            let rect = CGRect(
                x: max(0, (box.minX - box.width * 0.3)) * width,
                y: max(0, (1 - box.maxY - box.height * 0.3)) * height,
                width: min(width, box.width * 1.6 * width),
                height: min(height, box.height * 1.6 * height))
            guard rect.width > 8, rect.height > 8,
                  let cropped = cgImage.cropping(to: rect) else {
                continuation.resume(returning: nil)
                return
            }
            let printRequest = VNGenerateImageFeaturePrintRequest()
            let printHandler = VNImageRequestHandler(cgImage: cropped, options: [:])
            do {
                try printHandler.perform([printRequest])
                continuation.resume(
                    returning: printRequest.results?.first as? VNFeaturePrintObservation)
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }
}

// MARK: - Memories slideshow («فيديو ذكريات»)

struct MemoriesVideoView: View {
    let files: [APIClient.RemoteFile]
    let base: String
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var image: UIImage?
    @State private var playing = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .id(index)
                    .transition(.opacity)
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer()
                    Text("ذكريات · \(index + 1)/\(max(files.count, 1))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        playing.toggle()
                    } label: {
                        Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding()
                Spacer()
                if files.indices.contains(index) {
                    Text(Date(timeIntervalSince1970: files[index].createdAt)
                        .formatted(date: .long, time: .omitted))
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.bottom, 24)
                }
            }
        }
        .task(id: index) { await loadCurrent() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if playing, files.count > 1 {
                    withAnimation(.easeInOut(duration: 0.6)) {
                        index = (index + 1) % files.count
                    }
                }
            }
        }
        .onTapGesture {
            if files.count > 1 {
                withAnimation(.easeInOut(duration: 0.4)) {
                    index = (index + 1) % files.count
                }
            }
        }
    }

    private func loadCurrent() async {
        guard files.indices.contains(index),
              let token = KeychainStore.appToken else { return }
        let file = files[index]
        image = await APIClient.thumbImage(base: base, token: token,
                                           file: file, maxPixel: 800)
        // Warm the next slide so the 3s cadence never waits on network.
        if files.count > 1 {
            let next = files[(index + 1) % files.count]
            Task {
                _ = await APIClient.thumbImage(base: base, token: token,
                                               file: next, maxPixel: 800,
                                               priority: .utility)
            }
        }
    }
}

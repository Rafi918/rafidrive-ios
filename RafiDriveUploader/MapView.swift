import CoreLocation
import MapKit
import SwiftUI
import UIKit

/// Photo map: pins with thumbnails for every file that carries GPS
/// (extracted server-side from EXIF at upload). Tap a pin to open
/// the photo; near-identical coordinates group into one pin with a
/// count badge that opens a short list. The secret folder never
/// appears here — same rule as the gallery before biometric unlock.
/// No user-location request: the map only shows the vault's places.
struct MapView: View {
    @State private var files: [APIClient.RemoteFile] = []
    @State private var base = ""
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var sheet: MapSheet?
    // Baghdad until the pins load and the camera fits them.
    @State private var camera: MapCameraPosition = .region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 33.31, longitude: 44.40),
        span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)))

    /// Pins grouped by ~11m cells (4 decimal places): a burst of
    /// photos from one spot is one pin, not a stack of thumbnails.
    /// Cached in @State — as a computed property it would regroup
    /// the whole library on every camera move.
    @State private var groups: [PinGroup] = []

    private func recomputeGroups() {
        var byCell: [String: [APIClient.RemoteFile]] = [:]
        for file in files {
            guard let lat = file.lat, let lon = file.lon else { continue }
            let key = "\(Int((lat * 10000).rounded()))/\(Int((lon * 10000).rounded()))"
            byCell[key, default: []].append(file)
        }
        groups = byCell.values.map(PinGroup.init)
            .sorted { $0.files[0].id < $1.files[0].id }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Map(position: $camera) {
                    ForEach(groups) { group in
                        Annotation(coordinate: group.coordinate) {
                            MapPin(file: group.files[0], base: base,
                                   count: group.files.count)
                                .onTapGesture { open(group) }
                        } label: {
                            Text("")
                        }
                    }
                }
                .mapStyle(.standard(elevation: .flat))
                .ignoresSafeArea(edges: .bottom)

                if isLoading && files.isEmpty {
                    ProgressView()
                        .padding(18)
                        .glassCard(cornerRadius: 20)
                } else if files.isEmpty && !isLoading {
                    VStack(spacing: 8) {
                        Image(systemName: "mappin.slash")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(errorText ?? "لا مواقع بعد")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .glassCard(cornerRadius: 20)
                    .padding(.horizontal, 32)
                }
            }
            .navigationTitle("الخريطة")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !files.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Text("\(files.count)")
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .glassCard(cornerRadius: 12)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("تحديث الخريطة")
                    .disabled(isLoading)
                }
            }
            .sheet(item: $sheet) { item in
                switch item {
                case .detail(let file):
                    GalleryDetailView(file: file, base: base) {
                        Task { await load() }
                    }
                case .cluster(let group):
                    ClusterListView(group: group, base: base) { file in
                        sheet = .detail(file)
                    }
                }
            }
            .task { await load() }
            .onChange(of: files) { _, _ in recomputeGroups() }
        }
    }

    private func open(_ group: PinGroup) {
        if group.files.count == 1 {
            sheet = .detail(group.files[0])
        } else {
            sheet = .cluster(group)
        }
    }

    private func load() async {
        guard KeychainStore.isConfigured,
              let token = KeychainStore.appToken else {
            errorText = "أدخل الرابط والتوكن من الإعدادات أولاً"
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let resolved = try await APIClient.resolveBaseURL()
            base = resolved.base
            let located = try await APIClient.fetchMapFiles(
                base: resolved.base, token: token)
            files = located.filter { $0.folder != GalleryView.secretFolder }
            errorText = nil
            fitCamera()
            APIClient.prefetchThumbs(base: resolved.base, token: token,
                                     files: Array(files.prefix(60)))
        } catch {
            APIClient.invalidateResolvedBase()
            errorText = APIClient.friendly(error)
        }
    }

    /// Frame every pin once loaded (padded, with a floor so a single
    /// photo does not zoom to street level and a ceiling so one
    /// far-away trip does not flatten the rest).
    private func fitCamera() {
        let coords = files.compactMap { file -> CLLocationCoordinate2D? in
            guard let lat = file.lat, let lon = file.lon else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        guard let first = coords.first else { return }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for coord in coords {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }
        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(
            latitudeDelta: min(60, max(0.05, (maxLat - minLat) * 1.4)),
            longitudeDelta: min(60, max(0.05, (maxLon - minLon) * 1.4)))
        withAnimation(.easeInOut(duration: 0.6)) {
            camera = .region(MKCoordinateRegion(center: center, span: span))
        }
    }
}

struct PinGroup: Identifiable {
    let files: [APIClient.RemoteFile]
    var id: Int { files[0].id }
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: files[0].lat ?? 0,
                               longitude: files[0].lon ?? 0)
    }
}

enum MapSheet: Identifiable {
    case detail(APIClient.RemoteFile)
    case cluster(PinGroup)
    var id: String {
        switch self {
        case .detail(let file): return "detail-\(file.id)"
        case .cluster(let group): return "cluster-\(group.id)-\(group.files.count)"
        }
    }
}

/// Thumbnail pin: glassy ring in the app's colourful gradient,
/// count badge for grouped photos, small tail dot on the point.
struct MapPin: View {
    let file: APIClient.RemoteFile
    let base: String
    let count: Int
    @State private var image: UIImage?

    init(file: APIClient.RemoteFile, base: String, count: Int) {
        self.file = file
        self.base = base
        self.count = count
        _image = State(initialValue: ThumbCache.shared.cachedImage(
            key: file.cacheKey, maxPixel: 192))
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: file.isVideo ? "video.fill" : "photo.fill")
                            .font(.body)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(
                                LinearGradient(
                                    colors: [.pink, .purple, .cyan],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing))
                    }
                }
                .frame(width: 46, height: 46)
                .clipShape(Circle())
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(colors: [.pink, .purple, .cyan],
                                       startPoint: .topLeading,
                                       endPoint: .bottomTrailing),
                        lineWidth: 2.5))
                .shadow(color: .black.opacity(0.3), radius: 4, y: 2)

                if count > 1 {
                    Text("\(count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            LinearGradient(colors: [.pink, .purple],
                                           startPoint: .leading,
                                           endPoint: .trailing),
                            in: Capsule())
                        .overlay(Capsule().strokeBorder(.white, lineWidth: 1.5))
                        .offset(x: 6, y: -4)
                }
            }
            Circle()
                .fill(.purple)
                .frame(width: 6, height: 6)
                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
        }
        .task(id: file.id) {
            guard file.thumb, image == nil, !base.isEmpty,
                  let token = KeychainStore.appToken else { return }
            image = await APIClient.thumbImage(
                base: base, token: token, file: file, maxPixel: 192)
        }
        .accessibilityLabel(count > 1 ? "\(count) ملفات هنا" : file.name)
    }
}

/// Grouped pin contents: tap a row to open that photo.
struct ClusterListView: View {
    let group: PinGroup
    let base: String
    var onPick: (APIClient.RemoteFile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(group.files) { file in
                Button {
                    onPick(file)
                } label: {
                    HStack(spacing: 12) {
                        GalleryCell(file: file, base: base,
                                    checked: false, selecting: false)
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(Date(timeIntervalSince1970: file.createdAt)
                                .formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
            }
            .scrollContentBackground(.hidden)
            .background(
                LinearGradient(
                    colors: [Color.purple.opacity(0.14), Color(.systemBackground)],
                    startPoint: .top, endPoint: .center)
                    .ignoresSafeArea())
            .navigationTitle("\(group.files.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("إغلاق") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

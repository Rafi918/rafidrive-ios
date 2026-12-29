import AVFoundation
import AVKit
import ImageIO
import SwiftUI
import UIKit

/// In-app gallery over the vault (Immich / Google Photos pattern):
/// grid + albums (folders) + search + memories + secret folder,
/// multi-select delete/download, detail with video streaming,
/// download/share and expiring share links. All via the app-token
/// lane; the server stays the source of truth.
struct GalleryView: View {
    @EnvironmentObject private var engine: UploadEngine
    @State private var files: [APIClient.RemoteFile] = []
    @State private var folders: [String] = []
    @State private var filter = "all"
    @State private var album: String? = nil
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var base = ""
    @State private var selected: APIClient.RemoteFile?
    @State private var selecting = false
    @State private var checked: Set<Int> = []
    @State private var secretUnlocked = false
    @State private var busy = false
    @State private var shareURL: ShareURLItem?
    @State private var showPeople = false
    @State private var showMemoriesVideo = false
    @State private var showSlideshow = false
    @State private var showAlbumShare = false

    static let secretFolder = "سري"

    // Filtered lists are cached in @State and recomputed only when an
    // input changes. As computed properties they re-filtered the whole
    // vault (plus Calendar math per file for memories) on EVERY body
    // evaluation — every checkmark toggle, every scroll-driven redraw.
    @State private var visible: [APIClient.RemoteFile] = []
    @State private var memories: [APIClient.RemoteFile] = []
    @State private var visibleIndexByID: [Int: Int] = [:]
    @State private var prefetchedUpTo = 0

    private func recomputeVisible() {
        visible = files.filter { file in
            if file.folder == Self.secretFolder && !secretUnlocked { return false }
            if let album, file.folder != album { return false }
            if !searchText.isEmpty {
                let inName = file.name.localizedCaseInsensitiveContains(searchText)
                    || file.folder.localizedCaseInsensitiveContains(searchText)
                let inTags = ContentTags.shared.tags(for: file.id)
                    .contains { $0.localizedCaseInsensitiveContains(searchText) }
                if !inName && !inTags { return false }
            }
            return true
        }
        visibleIndexByID = Dictionary(
            uniqueKeysWithValues: visible.enumerated().map { ($0.element.id, $0.offset) })
        prefetchedUpTo = 0
    }

    /// «مثل هذا اليوم»: same month/day in earlier years.
    private func recomputeMemories() {
        let cal = Calendar.current
        let now = Date()
        let month = cal.component(.month, from: now)
        let day = cal.component(.day, from: now)
        let year = cal.component(.year, from: now)
        memories = files.filter { file in
            guard file.isPhoto || file.isVideo else { return false }
            if file.folder == Self.secretFolder && !secretUnlocked { return false }
            let date = Date(timeIntervalSince1970: file.createdAt)
            return cal.component(.month, from: date) == month
                && cal.component(.day, from: date) == day
                && cal.component(.year, from: date) < year
        }
    }

    /// Warm thumbs ~48 cells ahead of the scroll position so cells
    /// arrive already decoded instead of fetching on appearance.
    private func prefetchAhead(from file: APIClient.RemoteFile) {
        guard let index = visibleIndexByID[file.id],
              index + 36 > prefetchedUpTo,
              let token = KeychainStore.appToken, !base.isEmpty else { return }
        let end = min(index + 48, visible.count)
        guard end > index else { return }
        prefetchedUpTo = end
        APIClient.prefetchThumbs(base: base, token: token,
                                 files: Array(visible[index..<end]))
    }

    /// Neighbours in grid order, for original prefetch in detail.
    private func neighbours(of file: APIClient.RemoteFile)
        -> [APIClient.RemoteFile] {
        guard let index = visibleIndexByID[file.id] else { return [] }
        var result: [APIClient.RemoteFile] = []
        if index > 0 { result.append(visible[index - 1]) }
        if index + 1 < visible.count { result.append(visible[index + 1]) }
        return result
    }

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 3)]

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()
                ScrollView {
                    VStack(spacing: 14) {
                        filterChips
                        if !folders.isEmpty { albumChips }
                        if !memories.isEmpty && searchText.isEmpty && album == nil {
                            memoriesStrip
                        }
                        if let errorText {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)
                        }
                        if visible.isEmpty && !isLoading {
                            emptyState
                        } else {
                            LazyVGrid(columns: columns, spacing: 3) {
                                ForEach(visible) { file in
                                    GalleryCell(file: file, base: base,
                                                checked: checked.contains(file.id),
                                                selecting: selecting)
                                        .onTapGesture { tap(file) }
                                        .onLongPressGesture {
                                            selecting = true
                                            checked.insert(file.id)
                                        }
                                        .onAppear { prefetchAhead(from: file) }
                                }
                            }
                            .padding(.horizontal, 3)
                        }
                    }
                    .padding(.vertical, 12)
                }
                .refreshable { await load() }
                if isLoading && files.isEmpty {
                    ProgressView("يُحمّل المعرض…")
                }
            }
            .navigationTitle("المعرض")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "بحث بالاسم أو المحتوى")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if selecting {
                        Button("إلغاء") {
                            selecting = false
                            checked = []
                        }
                    } else {
                        Menu {
                            Button("تحديد متعدد", systemImage: "checkmark.circle") {
                                selecting = true
                            }
                            Button("أشخاص", systemImage: "person.2.fill") {
                                showPeople = true
                            }
                            Button("عرض شرائح", systemImage: "play.rectangle.on.rectangle") {
                                showSlideshow = true
                            }
                            if album != nil {
                                Button("مشاركة الألبوم", systemImage: "link") {
                                    showAlbumShare = true
                                }
                            }
                            if files.contains(where: { $0.folder == Self.secretFolder }) {
                                Button(secretUnlocked ? "قفل المجلد السري" : "فتح المجلد السري",
                                       systemImage: "lock.fill") {
                                    Task { await toggleSecret() }
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("خيارات المعرض")
                    }
                }
                if selecting && !checked.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 16) {
                            Button {
                                Task { await downloadChecked() }
                            } label: {
                                Image(systemName: "arrow.down.circle")
                            }
                            .accessibilityLabel("تنزيل المحدد")
                            Button(role: .destructive) {
                                Task { await deleteChecked() }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel("حذف المحدد")
                        }
                        .disabled(busy)
                    }
                }
            }
            .sheet(item: $selected) { file in
                GalleryDetailView(file: file, base: base,
                                  neighbours: neighbours(of: file)) {
                    Task { await load() }
                }
            }
            .sheet(isPresented: $showPeople) {
                PeopleView(files: files.filter { $0.isPhoto }, base: base)
            }
            .sheet(isPresented: $showMemoriesVideo) {
                MemoriesVideoView(files: memories, base: base)
            }
            .sheet(item: $shareURL) { item in
                ShareSheet(items: [item.url])
            }
            .sheet(isPresented: $showSlideshow) {
                MemoriesVideoView(files: visible.filter { $0.isPhoto }, base: base)
            }
            .confirmationDialog("مشاركة الألبوم", isPresented: $showAlbumShare) {
                Button("يوم واحد") { Task { await makeAlbumLink(hours: 24) } }
                Button("أسبوع") { Task { await makeAlbumLink(hours: 24 * 7) } }
                Button("إلغاء", role: .cancel) {}
            } message: {
                Text("من عنده الرابط ينزّل الألبوم كله مضغوطاً حتى ينتهي الوقت.")
            }
            .task { await load() }
            .onChange(of: filter) { _, _ in Task { await load() } }
            .onChange(of: files) { _, _ in
                recomputeVisible()
                recomputeMemories()
            }
            .onChange(of: album) { _, _ in recomputeVisible() }
            .onChange(of: searchText) { _, _ in recomputeVisible() }
            .onChange(of: secretUnlocked) { _, _ in
                recomputeVisible()
                recomputeMemories()
            }
        }
    }

    // MARK: - Sections

    private var filterChips: some View {
        HStack(spacing: 8) {
            chip("الكل", value: "all")
            chip("صور", value: "photos")
            chip("فيديو", value: "videos")
            chip("ملفات", value: "files")
            Spacer()
            Text("\(visible.count)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
    }

    private func chip(_ label: String, value: String) -> some View {
        Button(label) { filter = value }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background {
                if filter == value {
                    Capsule().fill(LinearGradient.rafiGradient)
                } else {
                    Capsule().fill(Color(.secondarySystemFill))
                }
            }
            .foregroundStyle(filter == value ? Color.white : Color.primary)
    }

    private var albumChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                albumChip("كل الألبومات", value: nil)
                ForEach(folders, id: \.self) { folder in
                    if folder != Self.secretFolder || secretUnlocked {
                        albumChip(folder, value: folder)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func albumChip(_ label: String, value: String?) -> some View {
        Button {
            album = value
        } label: {
            Label(label, systemImage: value == Self.secretFolder ? "lock.fill" : "folder.fill")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .background {
            if album == value {
                Capsule().fill(LinearGradient.rafiGradientShort)
            } else {
                Capsule().fill(Color(.secondarySystemFill))
            }
        }
        .foregroundStyle(album == value ? Color.white : Color.primary)
    }

    private var memoriesStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("مثل هذا اليوم", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button {
                    showMemoriesVideo = true
                } label: {
                    Label("فيديو ذكريات", systemImage: "play.rectangle.fill")
                        .font(.footnote.weight(.semibold))
                }
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(memories) { file in
                        GalleryCell(file: file, base: base,
                                    checked: false, selecting: false)
                            .frame(width: 110, height: 110)
                            .onTapGesture { selected = file }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
            Text(searchText.isEmpty ? "لا ملفات بعد" : "لا نتائج")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 60)
    }

    // MARK: - Actions

    private func tap(_ file: APIClient.RemoteFile) {
        if selecting {
            if checked.contains(file.id) { checked.remove(file.id) }
            else { checked.insert(file.id) }
        } else {
            selected = file
        }
    }

    private func toggleSecret() async {
        if secretUnlocked {
            secretUnlocked = false
            if album == Self.secretFolder { album = nil }
        } else if await BiometricGate.authenticate(reason: "فتح المجلد السري") {
            secretUnlocked = true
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
            let result = try await APIClient.fetchFiles(
                base: resolved.base, token: token, filter: filter)
            files = result.files
            folders = result.folders
            errorText = nil
            // Warm the first screens of thumbs before the user scrolls;
            // onAppear prefetch takes over from there.
            APIClient.prefetchThumbs(base: resolved.base, token: token,
                                     files: Array(result.files.prefix(60)))
            // On-device content tags for search, in the background.
            ContentTags.shared.classify(files: result.files.filter { $0.isPhoto },
                                        base: resolved.base, token: token)
        } catch {
            // A cached route may have gone stale (left home Wi-Fi):
            // force re-resolution on the next load/pull-to-refresh.
            APIClient.invalidateResolvedBase()
            errorText = APIClient.friendly(error)
        }
    }

    private func makeAlbumLink(hours: Int) async {
        guard let album, let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            let path = try await APIClient.createAlbumShareLink(
                base: base, token: token, folder: album, hours: hours)
            shareURL = URL(string: APIClient.normalizedBase(base) + path).map(ShareURLItem.init)
        } catch {
            errorText = APIClient.friendly(error)
        }
    }

    private func deleteChecked() async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        var failures = 0
        for id in checked {
            do {
                try await APIClient.deleteOrRestore(
                    base: base, token: token, id: id, restore: false)
            } catch { failures += 1 }
        }
        if failures > 0 {
            errorText = "ما انحذف \(failures) ملف، حاول ثانية"
        }
        checked = []
        selecting = false
        await load()
    }

    private func downloadChecked() async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        var urls: [URL] = []
        var failures = 0
        let selected = files.filter { checked.contains($0.id) }
        // Two vault originals at a time: serial downloads left the
        // LAN idle between files; unbounded parallel would stampede
        // the Kali decrypt cache.
        var index = 0
        while index < selected.count {
            let batch = Array(selected[index..<min(index + 2, selected.count)])
            await withTaskGroup(of: Result<URL, Error>.self) { group in
                for file in batch {
                    group.addTask {
                        do {
                            let url = try await APIClient.downloadFile(
                                base: base, token: token, file: file)
                            return .success(url)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                for await result in group {
                    switch result {
                    case .success(let url): urls.append(url)
                    case .failure: failures += 1
                    }
                }
            }
            index += batch.count
        }
        if failures > 0 {
            errorText = "ما نزّل \(failures) ملف، حاول ثانية"
        }
        if let first = urls.first {
            shareURL = ShareURLItem(url: first)
            if urls.count > 1 {
                errorText = "نُزّل \(urls.count) ملفات — شاركها من هنا واحداً واحداً أو من الملفات"
            }
        }
        checked = []
        selecting = false
    }
}

struct ShareURLItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController,
                                context: Context) {}
}

// MARK: - Cell

struct GalleryCell: View {
    let file: APIClient.RemoteFile
    let base: String
    let checked: Bool
    let selecting: Bool
    @State private var image: UIImage?

    init(file: APIClient.RemoteFile, base: String,
         checked: Bool, selecting: Bool) {
        self.file = file
        self.base = base
        self.checked = checked
        self.selecting = selecting
        // Synchronous memory-cache hit: scrolling back shows the thumb
        // immediately, no placeholder flash, no refetch.
        _image = State(initialValue: ThumbCache.shared.cachedImage(
            key: file.cacheKey, maxPixel: 384))
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(Color(.secondarySystemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: file.isVideo ? "video.fill"
                      : file.isPhoto ? "photo.fill" : "doc.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if file.isVideo {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill")
                    if let duration = file.duration {
                        Text(Self.durationText(duration))
                            .monospacedDigit()
                    }
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.45), in: Capsule())
                .padding(5)
            }
            if selecting {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(checked ? Color.rafiViolet : Color.white)
                    .shadow(radius: 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topTrailing)
                    .padding(6)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .task(id: file.id) { await loadThumb() }
    }

    private func loadThumb() async {
        guard file.thumb, image == nil, !base.isEmpty,
              let token = KeychainStore.appToken else { return }
        image = await APIClient.thumbImage(base: base, token: token, file: file)
    }

    static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

// MARK: - Detail

struct GalleryDetailView: View {
    let file: APIClient.RemoteFile
    let base: String
    /// Grid neighbours whose originals get prefetched (low priority,
    /// after this photo is sharp) so the next open is instant.
    var neighbours: [APIClient.RemoteFile] = []
    var onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var sharpLoaded = false

    init(file: APIClient.RemoteFile, base: String,
         neighbours: [APIClient.RemoteFile] = [],
         onChanged: @escaping () -> Void) {
        self.file = file
        self.base = base
        self.neighbours = neighbours
        self.onChanged = onChanged
        // Thumb on screen from the first frame when cached — the
        // original then crossfades in, never a blank or a flash.
        _image = State(initialValue: file.isPhoto
            ? ThumbCache.shared.cachedImage(key: file.cacheKey, maxPixel: 800)
            : nil)
    }
    @State private var player: AVPlayer?
    @State private var loadingContent = true
    @State private var playerFailed = false
    @State private var busy = false
    @State private var shareItems: [Any]?
    @State private var errorText: String?
    @State private var showShareLink = false
    @State private var recording = false
    @State private var recorder: AVAudioRecorder?
    @EnvironmentObject private var engine: UploadEngine

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                content
            }
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("إغلاق") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("تنزيل ومشاركة", systemImage: "square.and.arrow.up") {
                            Task { await downloadAndShare() }
                        }
                        Button("رابط مشاركة مؤقت", systemImage: "link") {
                            showShareLink = true
                        }
                        Button("طباعة", systemImage: "printer") {
                            Task { await printFile() }
                        }
                        Button(recording ? "إيقاف التعليق الصوتي" : "تعليق صوتي",
                               systemImage: recording ? "stop.circle.fill" : "mic.fill") {
                            Task { await toggleVoiceComment() }
                        }
                        Button("حذف", systemImage: "trash", role: .destructive) {
                            Task { await deleteFile() }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(busy)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                    if let errorText {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    Text("\(ByteFormat.string(file.size)) · \(dateText)"
                         + (file.verified ? " · موثّق ✓" : " · دا يتوثّق…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if busy { ProgressView() }
                }
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
            }
            .sheet(isPresented: Binding(
                get: { shareItems != nil },
                set: { if !$0 { shareItems = nil } })) {
                if let shareItems { ShareSheet(items: shareItems) }
            }
            .confirmationDialog("رابط مشاركة مؤقت", isPresented: $showShareLink) {
                Button("ساعة واحدة") { Task { await makeShareLink(hours: 1) } }
                Button("يوم واحد") { Task { await makeShareLink(hours: 24) } }
                Button("أسبوع") { Task { await makeShareLink(hours: 24 * 7) } }
                Button("إلغاء", role: .cancel) {}
            } message: {
                Text("من عنده الرابط ينزّل هذا الملف فقط حتى ينتهي الوقت.")
            }
            .task { await loadContent() }
            .onDisappear { player?.pause() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if file.isVideo {
            if playerFailed {
                VStack(spacing: 12) {
                    Image(systemName: "play.slash")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("ما اشتغل الفيديو")
                        .foregroundStyle(.secondary)
                    Button("حاول ثانية") {
                        playerFailed = false
                        Task { await loadContent() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if let player {
                VideoPlayer(player: player)
            } else {
                ProgressView().tint(.white)
            }
        } else if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                // Identity flips when the sharp original lands, so the
                // thumb crossfades into it instead of snapping.
                .id(sharpLoaded)
                .transition(.opacity)
        } else if loadingContent {
            ProgressView().tint(.white)
        } else {
            VStack(spacing: 12) {
                Image(systemName: file.isPhoto ? "photo" : "doc")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text(file.name)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
    }

    private var dateText: String {
        Date(timeIntervalSince1970: file.createdAt)
            .formatted(date: .abbreviated, time: .shortened)
    }

    private func loadContent() async {
        guard let token = KeychainStore.appToken else {
            loadingContent = false
            errorText = "أدخل الرابط والتوكن من الإعدادات أولاً"
            return
        }
        loadingContent = true
        defer { loadingContent = false }
        if file.isVideo, let url = APIClient.fileURL(base: base, id: file.id,
                                                     what: "content") {
            // Token header on every AVPlayer request (HEAD included —
            // the server answers HEAD now instead of 501).
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": ["X-App-Token": token],
            ])
            let item = AVPlayerItem(asset: asset)
            player = AVPlayer(playerItem: item)
            player?.play()
            // Surface failure instead of a silent black screen.
            for _ in 0..<40 {
                if item.status == .failed {
                    playerFailed = true
                    errorText = "ما اشتغل الفيديو، حاول ثانية"
                    return
                }
                if item.status == .readyToPlay { return }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if item.status != .readyToPlay {
                playerFailed = true
                errorText = "الفيديو دا ياخذ وقت، حاول ثانية"
            }
        } else if file.isPhoto {
            // The sharp original is requested IMMEDIATELY, in parallel
            // with the thumb, at the highest task priority on the warm
            // control session (disk-cached after first view). Before,
            // the thumb download ran serially first and the original
            // then paid a cold URLSession.shared connection — that
            // serialization is exactly the "blurry for a while" delay.
            async let originalTask = APIClient.contentData(
                base: base, token: token, file: file)
            if image == nil {
                image = await APIClient.thumbImage(
                    base: base, token: token, file: file, maxPixel: 800)
            }
            if let data = await originalTask {
                // Downsample to screen class (2800px) off-main: full
                // 48MP decode is memory and hitch for zero visible
                // gain at fit-to-screen. No zoom gesture exists yet;
                // raise this if one is added.
                let decoded = await Task.detached(priority: .userInitiated) {
                    ThumbCache.decode(data, maxPixel: 2800)
                }.value
                if let decoded {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        image = decoded
                        sharpLoaded = true
                    }
                    prefetchNeighbours(token: token)
                    return
                }
            }
            if image == nil {
                errorText = "ما ظهرت الصورة، حاول ثانية"
            } else {
                prefetchNeighbours(token: token)
            }
        }
    }

    /// After this photo is sharp, warm the neighbours' originals at
    /// low priority so opening the next/previous photo is instant.
    /// (There is no in-detail swipe paging yet; this serves the
    /// open-close-open browsing pattern and any future paging.)
    private func prefetchNeighbours(token: String) {
        for neighbour in neighbours {
            APIClient.prefetchOriginal(base: base, token: token, file: neighbour)
        }
    }

    private func downloadAndShare() async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            let url = try await APIClient.downloadFile(base: base, token: token, file: file)
            shareItems = [url]
        } catch {
            errorText = APIClient.friendly(error)
        }
    }

    private func makeShareLink(hours: Int) async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            let path = try await APIClient.createShareLink(
                base: base, token: token, fileID: file.id, hours: hours)
            if let url = URL(string: APIClient.normalizedBase(base) + path) {
                shareItems = [url]
            }
        } catch {
            errorText = APIClient.friendly(error)
        }
    }

    private func printFile() async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            let url = try await APIClient.downloadFile(base: base, token: token, file: file)
            let controller = UIPrintInteractionController.shared
            let info = UIPrintInfo(dictionary: nil)
            info.jobName = file.name
            info.outputType = file.isPhoto ? .photo : .general
            controller.printInfo = info
            controller.printingItem = url
            controller.present(animated: true, completionHandler: nil)
        } catch {
            errorText = APIClient.friendly(error)
        }
    }

    /// Voice comment: record, then queue it beside the photo in the
    /// same album with a matching name.
    private func toggleVoiceComment() async {
        if recording {
            recorder?.stop()
            recording = false
            try? AVAudioSession.sharedInstance()
                .setActive(false, options: .notifyOthersOnDeactivation)
            guard let url = recorder?.url else { return }
            recorder = nil
            await engine.addFiles(urls: [url], folder: file.folder)
            errorText = nil
            return
        }
        if ControlSession.shared.continuousActive {
            errorText = "أوقف الوضع المستمر أولاً حتى تسجّل تعليقاً"
            return
        }
        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { ok in
                continuation.resume(returning: ok)
            }
        }
        guard granted else {
            errorText = "لا إذن للميكروفون"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
            let baseName = (file.name as NSString).deletingPathExtension
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(baseName)-تعليق.m4a")
            recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
            ])
            recorder?.record()
            recording = true
        } catch {
            errorText = APIClient.friendly(error)
        }
    }

    private func deleteFile() async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            try await APIClient.deleteOrRestore(
                base: base, token: token, id: file.id, restore: false)
            onChanged()
            dismiss()
        } catch {
            errorText = APIClient.friendly(error)
        }
    }
}

// MARK: - Trash

struct TrashView: View {
    @State private var files: [APIClient.RemoteFile] = []
    @State private var base = ""
    @State private var errorText: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()
                if files.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "trash")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("المهملات فارغة")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("المحذوف يبقى ٣٠ يوماً قبل المسح النهائي")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                        if let errorText {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                } else {
                    List(files) { file in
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
                                Text(ByteFormat.string(file.size))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("استرجاع") {
                                Task { await restore(file) }
                            }
                            .font(.subheadline.weight(.semibold))
                            .disabled(busy)
                        }
                        .listRowBackground(Color.clear)
                    }
                    .scrollContentBackground(.hidden)
                    .refreshable { await load() }
                }
            }
            .navigationTitle("المهملات")
            .navigationBarTitleDisplayMode(.inline)
            .task { await load() }
        }
    }

    private func load() async {
        guard let token = KeychainStore.appToken else { return }
        do {
            let resolved = try await APIClient.resolveBaseURL()
            base = resolved.base
            files = try await APIClient.fetchTrash(base: resolved.base, token: token)
            errorText = nil
        } catch {
            APIClient.invalidateResolvedBase()
            errorText = APIClient.friendly(error)
        }
    }

    private func restore(_ file: APIClient.RemoteFile) async {
        guard let token = KeychainStore.appToken else { return }
        busy = true
        defer { busy = false }
        do {
            try await APIClient.deleteOrRestore(
                base: base, token: token, id: file.id, restore: true)
        } catch {
            errorText = APIClient.friendly(error)
        }
        await load()
    }
}

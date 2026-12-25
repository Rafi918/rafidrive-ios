import PDFKit
import PhotosUI
import SwiftUI
import VisionKit
import UniformTypeIdentifiers
import UIKit

/// File-backed transferable for PhotosPicker: large videos are copied to a
/// temp file by the system instead of being loaded into memory as Data.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyToTemp(received.file)
        }
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyToTemp(received.file)
        }
        FileRepresentation(contentType: .data) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyToTemp(received.file)
        }
    }

    private static func copyToTemp(_ source: URL) throws -> PickedFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination)
        return PickedFile(url: destination)
    }
}

struct ContentView: View {
    @EnvironmentObject private var engine: UploadEngine
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showFolder = false
    @State private var showScanner = false
    @State private var showSettings = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var folder: String = KeychainStore.folder
    @State private var isImporting = false
    @State private var addedCount = 0
    @State private var searchText = ""
    @State private var sortOption: SortOption = .newest

    enum SortOption: String, CaseIterable {
        case newest = "الأحدث"
        case oldest = "الأقدم"
        case largest = "الأكبر"
        case name = "الاسم"
        case state = "الحالة"
    }

    private var visibleItems: [UploadItem] {
        var result = engine.items
        if !searchText.isEmpty {
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sortOption {
        case .newest: result.sort { $0.createdAt > $1.createdAt }
        case .oldest: result.sort { $0.createdAt < $1.createdAt }
        case .largest: result.sort { $0.size > $1.size }
        case .name: result.sort { $0.name < $1.name }
        case .state: result.sort { $0.state.rawValue < $1.state.rawValue }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            ZStack {
                background
                ScrollView {
                    VStack(spacing: 16) {
                        header
                        if let stats = engine.serverStats {
                            statsCard(stats)
                        }
                        pickCard
                        if !engine.items.isEmpty {
                            totalCard
                            queueList
                        } else {
                            emptyState
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
                }
                .refreshable { await engine.refreshConnection() }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .accessibilityLabel("الإعدادات")
                }
            }
            .photosPicker(isPresented: $showPhotos, selection: $photoItems,
                          maxSelectionCount: 0,
                          matching: .any(of: [.images, .videos, .livePhotos]))
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    importURLs(urls)
                case .failure(let error):
                    engine.lastImportError = APIClient.friendly(error)
                }
            }
            .fileImporter(isPresented: $showFolder, allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let folderURL = urls.first { importFolder(folderURL) }
                case .failure(let error):
                    engine.lastImportError = APIClient.friendly(error)
                }
            }
            .sheet(isPresented: $showScanner) {
                DocumentScannerView { pdfURL in
                    showScanner = false
                    if let pdfURL {
                        importURLs([pdfURL], folderOverride: "مستندات")
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environmentObject(engine)
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                importPhotos(items)
                photoItems = []
            }
            .onAppear {
                BackupManager.shared.startIfEnabled()
                if !KeychainStore.isConfigured { showSettings = true }
                Task { await engine.refreshConnection() }
            }
            .sensoryFeedback(.success, trigger: addedCount)
            .sensoryFeedback(.success, trigger: engine.completionTick)
            .alert("تعذّرت الإضافة", isPresented: Binding(
                get: { engine.lastImportError != nil },
                set: { if !$0 { engine.lastImportError = nil } }
            )) {
                Button("حسناً", role: .cancel) { engine.lastImportError = nil }
            } message: {
                Text(engine.lastImportError ?? "")
            }
        }
    }

    // MARK: - Sections

    private var background: some View {
        AuroraBackground()
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("RafiDrive")
                    .font(.largeTitle.bold())
                    .foregroundStyle(LinearGradient.rafiGradient)
                Text("رفع للخادم مباشرة")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await engine.refreshConnection() }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(engine.connection == .unknown ? Color.orange : Color.rafiCyan)
                        .frame(width: 8, height: 8)
                    Text(engine.connection.arabicLabel)
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .secondaryButton()
            .accessibilityLabel("حالة الاتصال: \(engine.connection.arabicLabel)")
        }
        .padding(.top, 8)
    }

    /// Vault usage from the server, 2x2 so every value gets half
    /// the card width: the old 4-across row clipped "297.4 MB" to
    /// "297…" and showed infinity twice (value + icon). Used space
    /// uses the compact form ("297MB") and carries the single ∞;
    /// photos/videos are separate cells, not a cramped "24·1".
    private func statsCard(_ stats: APIClient.ServerStats) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                            GridItem(.flexible(), spacing: 14)],
                  spacing: 12) {
            statCell(value: "\(stats.files)", label: "ملف",
                     icon: "tray.full.fill", tint: .rafiPink)
            statCell(value: ByteFormat.compact(stats.bytes),
                     label: "مستخدم · ∞",
                     icon: "internaldrive.fill", tint: .rafiViolet)
            if let photo = stats.photo, let video = stats.video {
                statCell(value: "\(photo)", label: "صور",
                         icon: "photo.fill", tint: .rafiCyan)
                statCell(value: "\(video)", label: "فيديو",
                         icon: "video.fill", tint: .rafiPink)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassCard(cornerRadius: 20)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func statCell(value: String, label: String, icon: String,
                          tint: Color) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(value)
                    .font(.headline.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .allowsTightening(true)
            }
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var pickCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(LinearGradient.rafiGradient)
                .symbolEffect(.bounce, value: addedCount)

            HStack(spacing: 12) {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    showPhotos = true
                } label: {
                    Label("صور", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .primaryButton()

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    showFiles = true
                } label: {
                    Label("ملفات", systemImage: "folder.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .secondaryButton()
            }
            HStack(spacing: 12) {
                Button {
                    showFolder = true
                } label: {
                    Label("مجلد كامل", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .secondaryButton()
                Button {
                    showScanner = true
                } label: {
                    Label("مسح مستند", systemImage: "doc.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .secondaryButton()
            }
            .disabled(isImporting)
            .disabled(isImporting)

            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                TextField("المجلد (اختياري)", text: $folder)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .onChange(of: folder) { _, value in KeychainStore.folder = value }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))

            if isImporting {
                ProgressView("يجهّز الملفات…")
                    .font(.footnote)
            }
        }
        .padding(20)
        .glassCard()
    }

    private var totalCard: some View {
        VStack(spacing: 8) {
            HStack {
                Text("الإجمالي")
                    .font(.headline)
                Spacer()
                Text("\(engine.doneCount)/\(engine.items.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if engine.doneCount > 0 {
                    Button("مسح المكتمل") { engine.clearDone() }
                        .font(.footnote)
                }
            }
            if engine.totalSpeed > 1024 {
                HStack(spacing: 6) {
                    Image(systemName: "speedometer")
                    Text("\(ByteFormat.string(Int64(engine.totalSpeed)))/ث")
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.rafiAccent)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ProgressView(value: engine.totalProgress)
                .tint(Color.rafiAccent)
                .animation(.spring(duration: 0.5), value: engine.totalProgress)
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("بحث", text: $searchText)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.quaternary.opacity(0.5),
                            in: RoundedRectangle(cornerRadius: 10))
                Menu {
                    ForEach(SortOption.allCases, id: \.self) { option in
                        Button {
                            sortOption = option
                        } label: {
                            if option == sortOption {
                                Label(option.rawValue, systemImage: "checkmark")
                            } else {
                                Text(option.rawValue)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel("فرز")
                Button {
                    engine.pauseAll()
                } label: {
                    Image(systemName: "pause.fill")
                }
                .accessibilityLabel("إيقاف الكل")
                Button {
                    engine.resumeAll()
                } label: {
                    Image(systemName: "play.fill")
                }
                .accessibilityLabel("استئناف الكل")
                if engine.failedCount > 0 {
                    Button {
                        engine.retryFailed()
                    } label: {
                        Label("إعادة الفاشل (\(engine.failedCount))",
                              systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.red)
                }
            }
            .font(.subheadline)
        }
        .padding(16)
        .glassCard(cornerRadius: 20)
    }

    private var queueList: some View {
        // Lazy: only on-screen rows are built. A plain VStack built
        // every row (and its thumbnail task) for the whole queue.
        LazyVStack(spacing: 10) {
            ForEach(visibleItems) { item in
                UploadRow(item: item)
                    .environmentObject(engine)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.45, bounce: 0.25), value: visibleItems.map(\.id))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
            Text("لا ملفات بعد")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("اختر صوراً أو ملفات، أو شاركها من المعرض")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 40)
    }

    // MARK: - Import

    private func importURLs(_ urls: [URL], folderOverride: String? = nil) {
        isImporting = true
        Task {
            await engine.addFiles(urls: urls, folder: folderOverride ?? folder)
            isImporting = false
            addedCount += urls.count
        }
    }

    /// Copy a whole folder from Files, keeping its subfolder structure
    /// as vault albums.
    private func importFolder(_ folderURL: URL) {
        isImporting = true
        Task {
            let accessing = folderURL.startAccessingSecurityScopedResource()
            defer { if accessing { folderURL.stopAccessingSecurityScopedResource() } }
            var groups: [String: [URL]] = [:]
            let base = folderURL.deletingLastPathComponent().path
            if let enumerator = FileManager.default.enumerator(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]) {
                for case let url as URL in enumerator {
                    let isFile = (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                    guard isFile else { continue }
                    let relativeDir = url.deletingLastPathComponent().path
                        .replacingOccurrences(of: base + "/", with: "")
                    groups[relativeDir, default: []].append(url)
                }
            }
            var total = 0
            for (dir, urls) in groups {
                await engine.addFiles(urls: urls, folder: dir)
                total += urls.count
            }
            if total == 0 {
                engine.lastImportError = "المجلد فارغ"
            }
            isImporting = false
            addedCount += total
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) {
        isImporting = true
        Task {
            // Load transferables 4-wide: a bulk pick used to copy out
            // of Photos strictly one file at a time. Order preserved.
            var slots: [URL?] = Array(repeating: nil, count: items.count)
            var failures = 0
            var index = 0
            while index < items.count {
                let batch = Array(items[index..<min(index + 4, items.count)])
                let results = await withTaskGroup(
                    of: (Int, URL?).self) { group in
                    for (offset, item) in batch.enumerated() {
                        group.addTask {
                            let picked = try? await item.loadTransferable(
                                type: PickedFile.self)
                            return (offset, picked?.url)
                        }
                    }
                    var collected: [(Int, URL?)] = []
                    for await result in group { collected.append(result) }
                    return collected
                }
                for (offset, url) in results {
                    if let url { slots[index + offset] = url }
                    else { failures += 1 }
                }
                index += batch.count
            }
            let urls = slots.compactMap { $0 }
            if failures > 0 {
                engine.lastImportError = "تعذّر تجهيز \(failures) عنصر من المعرض."
            }
            await engine.addFiles(urls: urls, folder: folder)
            isImporting = false
            addedCount += urls.count
        }
    }
}

struct UploadRow: View {
    @EnvironmentObject private var engine: UploadEngine
    let item: UploadItem

    var body: some View {
        HStack(spacing: 12) {
            ThumbnailView(item: item)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(item.state.arabicLabel)
                    Text("·")
                    Text("\(ByteFormat.string(item.bytesSent)) / \(ByteFormat.string(item.size))")
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                // Why it is waiting (gate/backoff/preparing) — a bare
                // «بالانتظار» at 0% reads as a hang.
                if let reason = engine.waitReasons[item.id] {
                    Text(reason)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                if item.state == .uploading, let speed = engine.speeds[item.id],
                   speed > 1024 {
                    HStack(spacing: 6) {
                        Text("\(ByteFormat.string(Int64(speed)))/ث")
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        if let eta = engine.eta(for: item) {
                            Text("· باقي \(Self.etaText(eta))")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.rafiAccent)
                }
                if item.state == .uploading || item.state == .queued {
                    ProgressView(value: item.progress)
                        .tint(Color.rafiAccent)
                        .animation(.spring(duration: 0.4), value: item.progress)
                }
                if let error = item.errorMessage,
                   item.state == .failed || item.state == .queued {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(item.state == .failed
                                         ? Color.red : Color.orange)
                        .lineLimit(2)
                }
            }

            Spacer()

            if item.state == .done || item.state == .duplicate {
                Image(systemName: item.state == .done
                      ? "checkmark.circle.fill" : "doc.on.doc.fill")
                    .foregroundStyle(item.state == .done ? Color.rafiCyan : Color.secondary)
                    .font(.title3)
                    .symbolEffect(.bounce, value: item.state)
            } else {
                Text("\(Int(item.progress * 100))٪")
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }

            Menu {
                if item.state == .queued {
                    Button("ارفع الآن", systemImage: "play.fill") {
                        engine.uploadNow(item.id)
                    }
                }
                if item.state == .uploading || item.state == .queued {
                    Button("إيقاف مؤقت", systemImage: "pause.fill") { engine.pause(item.id) }
                }
                if item.state == .paused || item.state == .failed {
                    Button(item.state == .failed ? "إعادة المحاولة" : "استئناف",
                           systemImage: "arrow.clockwise") { engine.resume(item.id) }
                }
                if item.state == .queued || item.state == .paused || item.state == .failed {
                    Button("تدوير", systemImage: "rotate.right") {
                        engine.editImage(item.id, rotate: true)
                    }
                    Button("قص مربع", systemImage: "crop") {
                        engine.editImage(item.id, rotate: false)
                    }
                }
                Button("حذف", systemImage: "trash", role: .destructive) {
                    engine.remove(item.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("خيارات \(item.name)")
        }
        .padding(14)
        .glassCard(cornerRadius: 20)
        .contextMenu {
            if item.state == .queued {
                Button("ارفع الآن", systemImage: "play.fill") {
                    engine.uploadNow(item.id)
                }
            }
            if item.state == .uploading || item.state == .queued {
                Button("إيقاف مؤقت", systemImage: "pause.fill") { engine.pause(item.id) }
            }
            if item.state == .paused || item.state == .failed {
                Button(item.state == .failed ? "إعادة المحاولة" : "استئناف",
                       systemImage: "arrow.clockwise") { engine.resume(item.id) }
            }
            if item.state == .queued || item.state == .paused || item.state == .failed {
                Button("تدوير", systemImage: "rotate.right") {
                    engine.editImage(item.id, rotate: true)
                }
                Button("قص مربع", systemImage: "crop") {
                    engine.editImage(item.id, rotate: false)
                }
            }
            Button("حذف", systemImage: "trash", role: .destructive) {
                engine.remove(item.id)
            }
        }
    }

    private static func etaText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) ثانية" }
        if total < 3600 { return "\(total / 60) دقيقة" }
        return "\(total / 3600) ساعة \((total % 3600) / 60) دقيقة"
    }

    private var iconName: String {
        switch URL(fileURLWithPath: item.name).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp": return "photo.fill"
        case "mov", "mp4", "m4v", "avi", "mkv": return "video.fill"
        case "mp3", "m4a", "wav", "aac": return "music.note"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox.fill"
        case "pdf": return "doc.richtext.fill"
        default: return "doc.fill"
        }
    }

    private var iconColor: Color {
        item.state == .failed ? .red : Color.rafiAccent
    }
}


/// Document scanner -> one PDF queued for upload (VisionKit).
struct DocumentScannerView: UIViewControllerRepresentable {
    var onFinish: (URL?) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController,
                                context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onFinish: (URL?) -> Void
        init(onFinish: @escaping (URL?) -> Void) { self.onFinish = onFinish }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan) {
            let document = PDFDocument()
            for index in 0..<scan.pageCount {
                if let page = PDFPage(image: scan.imageOfPage(at: index)) {
                    document.insert(page, at: document.pageCount)
                }
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmm"
            let name = "مستند-\(formatter.string(from: Date())).pdf"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(name)
            if document.write(to: url) {
                onFinish(url)
            } else {
                onFinish(nil)
            }
        }

        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController) {
            onFinish(nil)
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error) {
            onFinish(nil)
        }
    }
}

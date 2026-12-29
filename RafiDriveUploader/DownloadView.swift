import QuickLook
import SwiftUI
import UIKit
import WebKit

/// «تنزيل» tab: paste a link, browse it inside the app, pick a file,
/// leave — the background engine finishes it alone. No file type is
/// refused: direct links of any extension download as-is, and the
/// page scan lists every link (known file types first).
struct DownloadView: View {
    @EnvironmentObject private var engine: UploadEngine
    @StateObject private var downloads = DownloadEngine.shared
    @State private var linkText = ""
    @State private var browserURL: URL?
    @State private var showBrowser = false
    @State private var message: String?
    @State private var clipboardLink: String?

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        header
                        if let clipboardLink, clipboardLink != linkText {
                            clipboardChip(clipboardLink)
                        }
                        linkCard
                        if !downloads.favorites.isEmpty {
                            favoritesRow
                        }
                        if !downloads.items.isEmpty {
                            listHeader
                            LazyVStack(spacing: 10) {
                                ForEach(downloads.items) { item in
                                    DownloadRow(item: item)
                                        .environmentObject(engine)
                                        .environmentObject(downloads)
                                        .transition(.asymmetric(
                                            insertion: .move(edge: .top)
                                                .combined(with: .opacity),
                                            removal: .opacity))
                                }
                            }
                            .animation(.spring(response: 0.45,
                                               dampingFraction: 0.85),
                                       value: downloads.items.map(\.id))
                        } else {
                            emptyState
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showBrowser) {
                if let browserURL {
                    BrowserSheet(initialURL: browserURL)
                        .environmentObject(downloads)
                }
            }
            .alert("تنبيه", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("حسناً", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .sensoryFeedback(.success, trigger: downloads.completionTick)
            .onAppear { checkClipboard() }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("تنزيل")
                    .font(.largeTitle.bold())
                    .foregroundStyle(LinearGradient.rafiGradient)
                Text("ينزّل بالخلفية وانت طالع")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if downloads.activeCount > 0 {
                Text("\(downloads.activeCount) شغال")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassCard(cornerRadius: 16)
            }
        }
        .padding(.top, 8)
    }

    private var linkCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(LinearGradient.rafiGradient)
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField("الصق الرابط هنا", text: $linkText)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { openBrowser() }
                Button {
                    if let pasted = UIPasteboard.general.string {
                        linkText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .accessibilityLabel("لصق")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(.quaternary.opacity(0.5),
                        in: RoundedRectangle(cornerRadius: 14))
            HStack(spacing: 12) {
                Button {
                    openBrowser()
                } label: {
                    Label("افتح بالمتصفح", systemImage: "safari.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .primaryButton()
                Button {
                    directDownload()
                } label: {
                    Label("نزّل مباشرة", systemImage: "arrow.down.to.line")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .secondaryButton()
            }
            if let url = normalizedURL() {
                Button {
                    downloads.toggleFavorite(url.absoluteString)
                } label: {
                    Label(downloads.isFavorite(url.absoluteString)
                          ? "بالمفضلة" : "ضيف للمفضلة",
                          systemImage: downloads.isFavorite(url.absoluteString)
                          ? "star.fill" : "star")
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        .padding(20)
        .glassCard()
    }

    private var listHeader: some View {
        HStack {
            Text("تنزيلاتي").font(.headline)
            Spacer()
            if downloads.items.contains(where: { $0.state == .done }) {
                Button("مسح المكتمل") { downloads.clearDone() }
                    .font(.footnote)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
            Text("لا تنزيلات بعد")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("الصق رابطاً واختر الملف، واطلع — يكمل وحده")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 40)
    }

    /// A link sitting in the clipboard (copied in Safari/YouTube)
    /// becomes one tap — no paste step. Detection only, never
    /// auto-download: iOS shows its paste banner and Rafi decides.
    private func checkClipboard() {
        guard UIPasteboard.general.hasURLs,
              let url = UIPasteboard.general.url,
              url.scheme == "http" || url.scheme == "https" else {
            clipboardLink = nil
            return
        }
        clipboardLink = url.absoluteString
    }

    private func clipboardChip(_ link: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard.fill")
                .foregroundStyle(LinearGradient.rafiGradient)
            VStack(alignment: .leading, spacing: 1) {
                Text("رابط بالحافظة").font(.caption.weight(.semibold))
                Text(link).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .environment(\.layoutDirection, .leftToRight)
            }
            Spacer()
            Button("نزّله") {
                linkText = link
                directDownload()
                clipboardLink = nil
            }
            .font(.subheadline.weight(.bold))
            Button("افتحه") {
                linkText = link
                openBrowser()
            }
            .font(.subheadline)
            Button {
                clipboardLink = nil
            } label: { Image(systemName: "xmark.circle.fill") }
                .foregroundStyle(.secondary)
                .accessibilityLabel("تجاهل")
        }
        .padding(14)
        .glassCard(cornerRadius: 20)
    }

    private var favoritesRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("المفضلة").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(downloads.favorites, id: \.self) { fav in
                        Button {
                            linkText = fav
                            openBrowser()
                        } label: {
                            Label(URL(string: fav)?.host ?? fav,
                                  systemImage: "star.fill")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .glassCard(cornerRadius: 16)
                        }
                        .contextMenu {
                            Button("نزّل مباشرة", systemImage: "arrow.down.to.line") {
                                if let url = URL(string: fav) {
                                    downloads.enqueue(url: url)
                                }
                            }
                            Button("حذف من المفضلة", systemImage: "star.slash",
                                   role: .destructive) {
                                downloads.toggleFavorite(fav)
                            }
                        }
                    }
                }
            }
        }
    }

    private func normalizedURL() -> URL? {
        var text = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains(" ") || !text.contains(".") {
            let query = text.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? text
            return URL(string: "https://duckduckgo.com/?q=\(query)")
        }
        if !text.lowercased().hasPrefix("http://"),
           !text.lowercased().hasPrefix("https://") {
            text = "https://" + text
        }
        return URL(string: text)
    }

    private func openBrowser() {
        guard let url = normalizedURL() else {
            message = "حط رابط أولاً"
            return
        }
        browserURL = url
        showBrowser = true
    }

    private func directDownload() {
        // Batch: several links pasted at once (one per line or
        // space-separated) all enqueue together.
        let parts = linkText.split(whereSeparator: { $0.isWhitespace })
        let urls = parts.compactMap { part -> URL? in
            var text = String(part)
            if !text.lowercased().hasPrefix("http://"),
               !text.lowercased().hasPrefix("https://") {
                text = "https://" + text
            }
            guard text.contains(".") else { return nil }
            return URL(string: text)
        }
        if urls.count > 1 {
            for url in urls { downloads.enqueue(url: url) }
            linkText = ""
            return
        }
        guard let url = normalizedURL() else {
            message = "حط رابط أولاً"
            return
        }
        downloads.enqueue(url: url)
        linkText = ""
    }
}

// MARK: - Row

struct DownloadRow: View {
    @EnvironmentObject private var engine: UploadEngine
    @EnvironmentObject private var downloads: DownloadEngine
    let item: DownloadItem
    @State private var shareURL: URL?
    @State private var savedToVault = false
    @State private var previewURL: URL?
    @State private var extractMessage: String?
    @State private var askPassword = false
    @State private var archivePassword = ""
    @State private var extracting = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title2)
                .foregroundStyle(LinearGradient.rafiGradient)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(item.state.arabicLabel)
                    Text("·")
                    if item.totalBytes > 0 {
                        Text("\(ByteFormat.string(item.bytesReceived)) / \(ByteFormat.string(item.totalBytes))")
                            .monospacedDigit()
                    } else {
                        Text(ByteFormat.string(item.bytesReceived))
                            .monospacedDigit()
                    }
                    if item.isSegmented, item.state == .downloading {
                        Text("· \(item.segments.filter { !$0.done }.count) أجزاء")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if item.state == .downloading,
                   let speed = downloads.speeds[item.id], speed > 1024 {
                    HStack(spacing: 6) {
                        Text("\(ByteFormat.string(Int64(speed)))/ث")
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        if let eta = downloads.eta(for: item) {
                            Text("· باقي \(Self.etaText(eta))")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.rafiAccent)
                }
                if item.state == .downloading || item.state == .queued {
                    if item.totalBytes > 0 {
                        ProgressView(value: item.progress)
                            .tint(Color.rafiAccent)
                            .animation(.spring(duration: 0.4), value: item.progress)
                    } else {
                        ProgressView().tint(Color.rafiAccent)
                    }
                }
                if item.state == .queued,
                   item.errorMessage == "ينتظر رجوع النت…" {
                    Label("ينتظر رجوع النت — يكمل وحده من نفس النقطة",
                          systemImage: "wifi.slash")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.orange)
                } else if let error = item.errorMessage,
                   item.state == .failed || item.state == .queued {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(item.state == .failed ? Color.red : Color.orange)
                        .lineLimit(2)
                }
                if let sha = item.sha256 {
                    Text("SHA-256: \(sha.prefix(16))…")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .environment(\.layoutDirection, .leftToRight)
                }
                if savedToVault {
                    Text("انحفظ بمكتبتك ✓")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.rafiCyan)
                }
            }
            Spacer()
            if item.state == .done {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.rafiCyan)
                    .font(.title3)
            } else if item.totalBytes > 0 {
                Text("\(Int(item.progress * 100))٪")
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            Menu {
                if item.state == .downloading || item.state == .queued {
                    Button("إيقاف مؤقت", systemImage: "pause.fill") {
                        downloads.pause(item.id)
                    }
                }
                if item.state == .paused || item.state == .failed {
                    Button(item.state == .failed ? "إعادة المحاولة" : "استئناف",
                           systemImage: "arrow.clockwise") {
                        downloads.resume(item.id)
                    }
                }
                if item.state == .done, let url = item.localURL {
                    Button("افتح", systemImage: "play.rectangle.fill") {
                        previewURL = url
                    }
                    if let sha = item.sha256 {
                        Button("انسخ بصمة SHA-256", systemImage: "checkmark.shield") {
                            UIPasteboard.general.string = sha
                        }
                    }
                    if ArchiveExtractor.isArchive(item.name) {
                        Button(extracting ? "دا يفك الضغط…" : "فك الضغط",
                               systemImage: "archivebox.fill") {
                            extract(password: nil)
                        }
                        .disabled(extracting)
                    }
                    Button("حفظ بمكتبتي", systemImage: "tray.and.arrow.up.fill") {
                        Task {
                            await engine.addFiles(urls: [url], folder: "تنزيلات")
                            savedToVault = true
                        }
                    }
                    Button("مشاركة / حفظ بالملفات", systemImage: "square.and.arrow.up") {
                        shareURL = url
                    }
                }
                Button("إلغاء وحذف", systemImage: "trash", role: .destructive) {
                    downloads.cancel(item.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
            }
            .accessibilityLabel("خيارات \(item.name)")
        }
        .padding(14)
        .glassCard(cornerRadius: 20)
        .quickLookPreview($previewURL)
        .alert("كلمة مرور الأرشيف", isPresented: $askPassword) {
            SecureField("كلمة المرور", text: $archivePassword)
            Button("فك الضغط") { extract(password: archivePassword) }
            Button("إلغاء", role: .cancel) {}
        }
        .alert("فك الضغط", isPresented: Binding(
            get: { extractMessage != nil },
            set: { if !$0 { extractMessage = nil } }
        )) {
            Button("حسناً", role: .cancel) { extractMessage = nil }
        } message: { Text(extractMessage ?? "") }
        .sheet(item: Binding(
            get: { shareURL.map { ShareItem(url: $0) } },
            set: { shareURL = $0?.url }
        )) { share in
            ActivityView(items: [share.url])
        }
    }

    private func extract(password: String?) {
        guard let url = item.localURL, !extracting else { return }
        extracting = true
        let folder = DownloadEngine.filesDirectory.appendingPathComponent(
            URL(fileURLWithPath: item.name).deletingPathExtension()
                .lastPathComponent + " (مفكوك)", isDirectory: true)
        Task.detached(priority: .userInitiated) {
            do {
                let count = try ArchiveExtractor.extract(
                    file: url, to: folder, password: password)
                await MainActor.run {
                    extracting = false
                    extractMessage =
                        "انفك \(count) ملف — تلكاه بتطبيق الملفات ← RafiDrive ← Downloads"
                }
            } catch ArchiveError.passwordNeeded {
                await MainActor.run {
                    extracting = false
                    askPassword = true
                }
            } catch {
                await MainActor.run {
                    extracting = false
                    extractMessage = (error as? LocalizedError)?
                        .errorDescription ?? "فشل فك الضغط"
                }
            }
        }
    }

    private var iconName: String {
        switch URL(fileURLWithPath: item.name).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp": return "photo.fill"
        case "mov", "mp4", "m4v", "avi", "mkv", "webm": return "video.fill"
        case "mp3", "m4a", "wav", "aac", "flac", "ogg": return "music.note"
        case "zip", "rar", "7z", "tar", "gz", "xz", "bz2": return "archivebox.fill"
        case "pdf", "epub": return "doc.richtext.fill"
        case "ipa", "apk", "exe", "dmg", "iso": return "app.badge.fill"
        default: return "doc.fill"
        }
    }

    private static func etaText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) ثانية" }
        if total < 3600 { return "\(total / 60) دقيقة" }
        return "\(total / 3600) ساعة \((total % 3600) / 60) دقيقة"
    }
}

private struct ReaderItem: Identifiable {
    let text: String
    var id: String { String(text.prefix(64)) }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController,
                                context: Context) {}
}

// MARK: - Browser

struct DiscoveredLink: Identifiable, Equatable {
    let url: URL
    let label: String
    var id: String { url.absoluteString }
    var isFileLike: Bool {
        DownloadBrowser.fileExtensions.contains(url.pathExtension.lowercased())
    }
}

enum DownloadBrowser {
    /// Known file types sort first in the page scan; every other
    /// link is still listed and downloadable — no type is refused.
    static let fileExtensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "zst",
        "pdf", "epub", "mobi", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "txt", "csv", "rtf", "odt",
        "mp4", "mkv", "mov", "avi", "webm", "m4v", "ts", "wmv", "flv",
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "wma",
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "svg", "tiff",
        "iso", "img", "dmg", "pkg", "ipa", "apk", "exe", "msi", "deb", "rpm",
        "bin", "dat", "srt", "ass", "torrent",
    ]
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
        + "Mobile/15E148 Safari/604.1"
}

/// A download the user tapped but has not confirmed yet — Safari
/// style: name (+ size when the server tells us) first, download
/// only after «تنزيل». Nothing starts before the confirmation.
struct PendingDownload: Identifiable {
    let id = UUID()
    let urls: [URL]
    let name: String

    var title: String {
        urls.count > 1 ? "تريد تنزّل \(urls.count) ملفات؟"
                       : "تريد تنزّل هذا الملف؟"
    }
    var message: String {
        if urls.count > 1 {
            let names = urls.prefix(5).map { DownloadEngine.fileName(from: $0) }
            var text = names.joined(separator: "\n")
            if urls.count > 5 { text += "\nوغيرها…" }
            return text
        }
        return name
    }
}

struct BrowserSheet: View {
    @EnvironmentObject private var downloads: DownloadEngine
    @Environment(\.dismiss) private var dismiss
    let initialURL: URL
    @StateObject private var model = BrowserModel()
    @State private var showLinks = false
    @State private var startedCount = 0
    @State private var pending: PendingDownload?
    @State private var showConfirm = false
    /// Picked in the links sheet; confirmed after that sheet closes
    /// so the alert never fights the sheet presentation.
    @State private var queuedURLs: [URL] = []
    // Probe results live outside `pending` so updating them never
    // re-presents the alert mid-read.
    @State private var addressText = ""
    @State private var readerText: String?
    @State private var probeName: String?
    @State private var probeSize: Int64?
    @State private var probeRanges = false
    @State private var probeETag: String?
    @State private var probeHeaders: [URL: [String: String]] = [:]
    @State private var isProbing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                if model.progress < 1, model.isLoading {
                    ProgressView(value: model.progress)
                        .tint(Color.rafiAccent)
                }
                ZStack {
                    WebView(model: model)
                        .ignoresSafeArea(edges: .bottom)
                    if let error = model.loadError {
                        VStack(spacing: 12) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 40))
                                .foregroundStyle(LinearGradient.rafiGradient)
                            Text(error).font(.headline)
                                .multilineTextAlignment(.center)
                            Button("حاول مرة ثانية") {
                                model.loadError = nil
                                model.reload()
                            }
                            .primaryButton()
                        }
                        .padding(24)
                        .glassCard()
                        .padding(32)
                    }
                }
            }
            .navigationTitle(model.title.isEmpty ? "المتصفح" : model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("تم") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { model.goBack() } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!model.canGoBack)
                    Button { model.goForward() } label: {
                        Image(systemName: "chevron.forward")
                    }
                    .disabled(!model.canGoForward)
                    Spacer()
                    Button {
                        model.scanLinks()
                        showLinks = true
                    } label: {
                        Label("ملفات الصفحة (\(model.links.count))",
                              systemImage: "arrow.down.doc.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    Spacer()
                    if model.isLoading {
                        Button { model.stop() } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("إيقاف التحميل")
                    } else {
                        Button { model.reload() } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("تحديث")
                    }
                    Menu {
                        Button("وضع القراءة", systemImage: "book.fill") {
                            Task { readerText = await model.readerText() }
                        }
                        Button(model.desktopMode ? "نسخة الهاتف" : "نسخة الكمبيوتر",
                               systemImage: "desktopcomputer") {
                            model.toggleDesktop()
                        }
                        Button("بحث بالصفحة", systemImage: "magnifyingglass") {
                            model.webView.findInteraction?
                                .presentFindNavigator(showingReplace: false)
                        }
                        if let current = model.currentURL {
                            Button("انسخ الرابط", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = current.absoluteString
                            }
                            ShareLink(item: current) {
                                Label("مشاركة", systemImage: "square.and.arrow.up")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("خيارات المتصفح")
                }
            }
            .sheet(isPresented: $showLinks, onDismiss: {
                guard !queuedURLs.isEmpty else { return }
                let urls = queuedURLs
                queuedURLs = []
                requestDownload(urls)
            }) {
                LinksSheet(links: model.links, onPick: { link in
                    queuedURLs = [link.url]
                }, onPickAll: { links in
                    queuedURLs = links.map(\.url)
                })
            }
            .alert(pending?.title ?? "تريد تنزّل هذا الملف؟",
                   isPresented: $showConfirm, presenting: pending) { item in
                Button("تنزيل") { confirmDownload(item) }
                Button("إلغاء", role: .cancel) { pending = nil }
            } message: { item in
                Text(confirmMessage(item))
            }
            .alert(model.jsDialog?.message ?? "",
                   isPresented: Binding(
                       get: { model.jsDialog != nil },
                       set: { if !$0 { model.jsDialog = nil } })) {
                if model.jsDialog?.isConfirm == true {
                    Button("موافق") {
                        model.jsDialog?.completion(true); model.jsDialog = nil
                    }
                    Button("إلغاء", role: .cancel) {
                        model.jsDialog?.completion(false); model.jsDialog = nil
                    }
                } else {
                    Button("حسناً") {
                        model.jsDialog?.completion(true); model.jsDialog = nil
                    }
                }
            }
            .sheet(item: Binding(
                get: { readerText.map { ReaderItem(text: $0) } },
                set: { readerText = $0?.text })) { item in
                NavigationStack {
                    ScrollView {
                        Text(item.text.isEmpty
                             ? "ما لكيت نصاً للقراءة بهذه الصفحة" : item.text)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(20)
                            .textSelection(.enabled)
                    }
                    .navigationTitle("وضع القراءة")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
            .sensoryFeedback(.success, trigger: startedCount)
            .onAppear {
                model.onDownload = { url in requestDownload([url]) }
                addressText = initialURL.absoluteString
                model.load(initialURL)
            }
            .onChange(of: model.address) { _, new in
                if !new.isEmpty { addressText = new }
            }
        }
    }

    private func goAddress() {
        var text = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.contains(" ") || !text.contains(".") {
            let q = text.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? text
            if let url = URL(string: "https://duckduckgo.com/?q=\(q)") {
                model.load(url)
            }
            return
        }
        if !text.lowercased().hasPrefix("http") { text = "https://" + text }
        if let url = URL(string: text) { model.load(url) }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("ابحث أو حط رابط", text: $addressText)
                .font(.footnote)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { goAddress() }
                .environment(\.layoutDirection, .leftToRight)
            if let current = model.currentURL {
                Button {
                    requestDownload([current])
                } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.title3)
                        .foregroundStyle(LinearGradient.rafiGradient)
                }
                .accessibilityLabel("نزّل هذه الصفحة كملف")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.quaternary.opacity(0.5),
                    in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Every browser/list download path lands here first: show the
    /// Safari-style confirmation (name, size when known) and start
    /// nothing until the user taps «تنزيل».
    private func requestDownload(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let item = PendingDownload(
            urls: urls, name: DownloadEngine.fileName(from: first))
        pending = item
        probeName = nil
        probeSize = nil
        probeRanges = false
        probeETag = nil
        probeHeaders = [:]
        isProbing = true
        showConfirm = true
        let id = item.id
        Task {
            var headersByURL: [URL: [String: String]] = [:]
            for url in urls {
                headersByURL[url] = await model.headers(for: url)
            }
            probeHeaders = headersByURL
            if urls.count == 1, let headers = headersByURL[first] {
                let info = await Self.probe(first, headers: headers)
                guard pending?.id == id else { return }
                if let name = info.name, !name.isEmpty { probeName = name }
                probeSize = info.size
                probeRanges = info.ranges
                probeETag = info.etag
            }
            guard pending?.id == id else { return }
            isProbing = false
        }
    }

    private func confirmMessage(_ item: PendingDownload) -> String {
        guard item.urls.count == 1 else { return item.message }
        let name = probeName ?? item.name
        if let probeSize, probeSize > 0 {
            return "\(name)\n\(ByteFormat.string(probeSize))"
        }
        return isProbing ? "\(name)\nدا أفحص الحجم…" : name
    }

    private func confirmDownload(_ item: PendingDownload) {
        pending = nil
        // Capture probe results now: enqueue creates background
        // tasks synchronously in the foreground with them, so
        // leaving the app right after «تنزيل» cannot stall or
        // discretionary-throttle the download.
        let knownTotal = item.urls.count == 1 ? (probeSize ?? -1) : -1
        let ranges = item.urls.count == 1 && probeRanges
        let name = item.urls.count == 1 ? (probeName ?? item.name) : nil
        let etag = item.urls.count == 1 ? probeETag : nil
        // Headers were prefetched while the confirm sheet was up, so
        // enqueue can create background tasks NOW, in the foreground.
        // The old per-URL Task often ran after the user left the app,
        // and iOS then treated those tasks as discretionary.
        var missing: [URL] = []
        for url in item.urls {
            if let headers = probeHeaders[url] {
                downloads.enqueue(
                    url: url, suggestedName: name, headers: headers,
                    knownTotal: knownTotal, acceptsRanges: ranges, etag: etag)
                startedCount += 1
            } else {
                missing.append(url)
            }
        }
        if !missing.isEmpty {
            Task {
                for url in missing {
                    let headers = await model.headers(for: url)
                    downloads.enqueue(
                        url: url, suggestedName: name, headers: headers,
                        knownTotal: knownTotal, acceptsRanges: ranges, etag: etag)
                    startedCount += 1
                }
            }
        }
    }

    /// HEAD first; if the host hides Range support, a 1-byte GET
    /// proves it. Any failure just means the dialog shows the name.
    private static func probe(_ url: URL, headers: [String: String])
        async -> (name: String?, size: Int64?, ranges: Bool, etag: String?) {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "HEAD"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        var name: String?
        var size: Int64?
        var ranges = false
        var etag: String?
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let http = response as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            if let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
                let marker = disposition.contains("filename*=") ? "filename*=" : "filename="
                if let range = disposition.range(of: marker) {
                    var raw = String(disposition[range.upperBound...])
                        .split(separator: ";").first.map(String.init) ?? ""
                    if let tick = raw.range(of: "''") { raw = String(raw[tick.upperBound...]) }
                    name = raw.trimmingCharacters(
                        in: CharacterSet(charactersIn: "\"' ")).removingPercentEncoding
                }
            }
            let length = http.value(forHTTPHeaderField: "Content-Length")
                .flatMap(Int64.init)
            size = length ?? (http.expectedContentLength > 0
                              ? http.expectedContentLength : nil)
            ranges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                .lowercased().contains("bytes")
            etag = TransferSupport.strongETag(http.value(forHTTPHeaderField: "ETag"))
        }
        if !ranges || (size ?? 0) <= 0 {
            var ranged = URLRequest(url: url, timeoutInterval: 8)
            ranged.httpMethod = "GET"
            ranged.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            ranged.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            for (key, value) in headers {
                ranged.setValue(value, forHTTPHeaderField: key)
            }
            if let (_, response) = try? await URLSession.shared.data(for: ranged),
               let http = response as? HTTPURLResponse, http.statusCode == 206 {
                ranges = true
                if let parsed = TransferSupport.parseContentRange(
                    http.value(forHTTPHeaderField: "Content-Range")),
                   let total = parsed.total, total > 0 {
                    size = total
                }
                if etag == nil {
                    etag = TransferSupport.strongETag(
                        http.value(forHTTPHeaderField: "ETag"))
                }
            }
        }
        return (name, size, ranges, etag)
    }
}

struct LinksSheet: View {
    @Environment(\.dismiss) private var dismiss
    let links: [DiscoveredLink]
    var onPick: (DiscoveredLink) -> Void
    var onPickAll: (([DiscoveredLink]) -> Void)?
    @State private var search = ""

    private var visible: [DiscoveredLink] {
        let sorted = links.sorted {
            ($0.isFileLike ? 0 : 1, $0.label) < ($1.isFileLike ? 0 : 1, $1.label)
        }
        guard !search.isEmpty else { return sorted }
        return sorted.filter {
            $0.label.localizedCaseInsensitiveContains(search)
                || $0.url.absoluteString.localizedCaseInsensitiveContains(search)
        }
    }

    private var fileLinks: [DiscoveredLink] { visible.filter(\.isFileLike) }

    var body: some View {
        NavigationStack {
            Group {
                if links.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.questionmark")
                            .font(.system(size: 36)).foregroundStyle(.tertiary)
                        Text("لا روابط ملفات بهذه الصفحة")
                            .foregroundStyle(.secondary)
                        Text("جرّب تفتح صفحة التنزيل نفسها")
                            .font(.footnote).foregroundStyle(.tertiary)
                    }
                } else {
                    List(visible) { link in
                        Button {
                            onPick(link)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: link.isFileLike
                                      ? "arrow.down.doc.fill" : "link")
                                    .foregroundStyle(link.isFileLike
                                                     ? Color.rafiViolet : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(link.label.isEmpty
                                         ? DownloadEngine.fileName(from: link.url)
                                         : link.label)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.primary)
                                    Text(link.url.host ?? link.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if !link.url.pathExtension.isEmpty {
                                    Text(link.url.pathExtension.uppercased())
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.rafiViolet.opacity(0.15),
                                                    in: Capsule())
                                }
                            }
                        }
                    }
                    .searchable(text: $search, prompt: "بحث")
                }
            }
            .navigationTitle("اختر ملفاً للتنزيل")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("إلغاء") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if fileLinks.count > 1, let onPickAll {
                        Button("نزّل الكل (\(fileLinks.count))") {
                            onPickAll(fileLinks)
                            dismiss()
                        }
                        .font(.subheadline.weight(.bold))
                    }
                }
            }
        }
    }
}

// MARK: - WKWebView plumbing

@MainActor
final class BrowserModel: ObservableObject {
    @Published var title = ""
    @Published var address = ""
    @Published var currentURL: URL?
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var links: [DiscoveredLink] = []
    @Published var loadError: String?
    @Published var jsDialog: JSDialog?
    @Published var desktopMode = false
    var onDownload: ((URL) -> Void)?

    struct JSDialog: Identifiable {
        let id = UUID()
        let message: String
        let isConfirm: Bool
        let completion: (Bool) -> Void
    }

    let webView: WKWebView
    private var progressObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var lastScannedURL: URL?

    init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.upgradeKnownHostsToHTTPS = true
        webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = DownloadBrowser.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false // our own long-press menu
        webView.scrollView.keyboardDismissMode = .onDrag
        webView.isFindInteractionEnabled = true
        webView.underPageBackgroundColor = .black
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(pullRefresh), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        progressObservation = webView.observe(\.estimatedProgress) { [weak self] view, _ in
            Task { @MainActor in
                self?.progress = view.estimatedProgress
                self?.isLoading = view.isLoading
            }
        }
        Self.installAdBlock(on: config)
        // SPA route changes (pushState) never fire didFinish, but
        // KVO on url does — rescan so «ملفات الصفحة» stays true.
        urlObservation = webView.observe(\.url) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, view.url != self.lastScannedURL else { return }
                self.lastScannedURL = view.url
                self.syncState()
                try? await Task.sleep(nanoseconds: 900_000_000)
                if view.url == self.lastScannedURL { self.scanLinks() }
            }
        }
    }

    /// Ad hosts blocked at network level + in navigation policy.
    /// Rotating popunder domains (rm358-style) are caught by the
    /// navigation heuristics in the Coordinator, not this list.
    static let adHosts: [String] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "adservice.google.com", "pagead2.googlesyndication.com",
        "amazon-adsystem.com", "ads.yahoo.com", "scorecardresearch.com",
        "outbrain.com", "taboola.com", "popads.net", "popcash.net",
        "propellerads.com", "adsterra.com", "exoclick.com",
        "hilltopads.net", "clickadu.com", "monetag.com", "richads.com",
        "admaven.com", "adcash.com", "juicyads.com", "trafficjunky.net",
        "plugrush.com", "adnium.com", "ero-advertising.com",
        "trafficstars.com", "realsrv.com", "tsyndicate.com",
        "onclickads.net", "onclickmax.com", "popmyads.com",
        "ad-maven.com", "clickaine.com", "adskeeper.com",
        "mgid.com", "revcontent.com", "content.ad", "zergnet.com",
        "onesignal.com", "pushwoosh.com", "gravitec.net",
        "pushengage.com", "subscribers.com", "izooto.com",
    ]

    static func isAdHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return adHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Light, safe ad/tracker blocking: known hosts + hiding the
    /// fake "allow notifications" prompts download sites inject.
    /// Compiled once by WebKit; never blocks page content itself.
    private static func installAdBlock(on config: WKWebViewConfiguration) {
        var rules = adHosts.map {
            "{\"trigger\":{\"url-filter\":\"^https?://([^/]+\\.)?\($0.replacingOccurrences(of: ".", with: "\\\\."))/\"},\"action\":{\"type\":\"block\"}}"
        }
        rules.append(
            "{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"css-display-none\","
            + "\"selector\":\"#onesignal-slidedown-container,.onesignal-slidedown-container,"
            + "#onesignal-popover-container,.push-notification-prompt,"
            + "[class*=notification-prompt],[id*=notification-prompt],"
            + "[class*=push-prompt],[id*=push-prompt]\"}}")
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "rafidrive-ads-v2",
            encodedContentRuleList: "[\(rules.joined(separator: ","))]") { list, _ in
            if let list { config.userContentController.add(list) }
        }
        // Notification API: always denied, silently — sites get a
        // clean "denied" instead of nagging Rafi. window.open with
        // no user activation (classic popunder) returns null.
        let guardJS = """
        (function(){
          try {
            var denied = function(){ return Promise.resolve('denied'); };
            if (window.Notification) {
              Notification.requestPermission = denied;
              try { Object.defineProperty(Notification, 'permission',
                    { get: function(){ return 'denied'; } }); } catch(e) {}
            }
          } catch(e) {}
          try {
            var realOpen = window.open;
            window.open = function(url, name, features) {
              if (navigator.userActivation &&
                  !navigator.userActivation.isActive) return null;
              return realOpen.call(window, url, name, features);
            };
          } catch(e) {}
        })();
        """
        config.userContentController.addUserScript(WKUserScript(
            source: guardJS, injectionTime: .atDocumentStart,
            forMainFrameOnly: false))
    }

    @objc private func pullRefresh() {
        webView.reload()
        webView.scrollView.refreshControl?.endRefreshing()
    }

    func load(_ url: URL) {
        loadError = nil
        webView.load(URLRequest(url: url))
    }
    func stop() { webView.stopLoading(); isLoading = false }
    func toggleDesktop() {
        desktopMode.toggle()
        webView.customUserAgent = desktopMode
            ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
              + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
              + "Version/17.0 Safari/605.1.15"
            : DownloadBrowser.userAgent
        webView.reload()
    }
    func find(_ text: String) {
        guard !text.isEmpty else { return }
        webView.find(text, configuration: WKFindConfiguration()) { _ in }
    }
    /// Reader mode: pull the article text out, clean and calm.
    func readerText() async -> String {
        let js = """
        (function(){var el=document.querySelector('article,main,[role=main]')||document.body;
        var t=(el.innerText||'').replace(/\\n{3,}/g,'\\n\\n').trim();
        return t.slice(0,60000);})()
        """
        let result = try? await webView.evaluateJavaScript(js)
        return (result as? String) ?? ""
    }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    func syncState() {
        title = webView.title ?? ""
        currentURL = webView.url
        address = webView.url?.absoluteString ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    /// Cookies for this host + UA, so the background task presents
    /// the same session the browser had.
    func headers(for url: URL) async -> [String: String] {
        var headers = ["User-Agent": DownloadBrowser.userAgent]
        let cookies = await webView.configuration.websiteDataStore
            .httpCookieStore.allCookies()
        let matching = cookies.filter { cookie in
            guard let host = url.host else { return false }
            let domain = cookie.domain.hasPrefix(".")
                ? String(cookie.domain.dropFirst()) : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        if !matching.isEmpty {
            headers["Cookie"] = matching
                .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
        if let current = currentURL {
            headers["Referer"] = current.absoluteString
        }
        return headers
    }

    /// Scan the loaded page for every link + media source.
    func scanLinks() {
        let js = """
        (function() {
          var seen = {}, out = [];
          function add(href, label) {
            if (!href || seen[href]) return;
            if (!/^https?:/i.test(href)) return;
            seen[href] = 1;
            out.push({u: href, t: (label || '').trim().slice(0, 120)});
          }
          document.querySelectorAll('a[href]').forEach(function(a) {
            add(a.href, a.innerText || a.title || '');
          });
          document.querySelectorAll('[data-download-url],[data-url],[data-href]')
            .forEach(function(m) {
              add(m.getAttribute('data-download-url') ||
                  m.getAttribute('data-url') ||
                  m.getAttribute('data-href'),
                  m.innerText || '');
            });
          document.querySelectorAll('form[action]')
            .forEach(function(f) { add(f.action, ''); });
          document.querySelectorAll('video[src], audio[src], source[src]')
            .forEach(function(m) { add(m.src, ''); });
          return JSON.stringify(out.slice(0, 300));
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let rows = try? JSONSerialization.jsonObject(with: data)
                    as? [[String: String]] else { return }
            let found = rows.compactMap { row -> DiscoveredLink? in
                guard let raw = row["u"], let url = URL(string: raw) else { return nil }
                return DiscoveredLink(url: url, label: row["t"] ?? "")
            }
            Task { @MainActor in self?.links = found }
        }
    }
}

struct WebView: UIViewRepresentable {
    @ObservedObject var model: BrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView.navigationDelegate = context.coordinator
        model.webView.uiDelegate = context.coordinator
        return model.webView
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let model: BrowserModel
        init(model: BrowserModel) { self.model = model }

        /// When the user last tapped a link/submitted a form —
        /// ad redirects fire within moments of a tap, real
        /// download pages navigate on the tap itself.
        private var lastUserTapAt = Date.distantPast
        private var lastMainHost: String?

        static func isFileURL(_ url: URL) -> Bool {
            if DownloadBrowser.fileExtensions
                .contains(url.pathExtension.lowercased()) { return true }
            // ?file=game.iso style links
            if let query = url.query?.lowercased() {
                for ext in DownloadBrowser.fileExtensions
                where query.contains("." + ext) { return true }
            }
            return false
        }

        private static func sameSite(_ a: String?, _ b: String?) -> Bool {
            guard let a = a?.lowercased(), let b = b?.lowercased()
            else { return false }
            if a == b { return true }
            let rootA = a.split(separator: ".").suffix(2).joined(separator: ".")
            let rootB = b.split(separator: ".").suffix(2).joined(separator: ".")
            return rootA == rootB
        }

        /// Tapping a download link hands it to the background
        /// engine (after Safari-style confirmation). Ad redirects
        /// and popunders are stopped here, before they hijack
        /// the page Rafi is on.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow); return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else {
                // tel:/mailto:/intent: etc — never leave the app
                // into an ad's hands.
                decisionHandler(.cancel); return
            }
            let userTapped = navigationAction.navigationType == .linkActivated
                || navigationAction.navigationType == .formSubmitted
            if userTapped { lastUserTapAt = Date() }

            if navigationAction.shouldPerformDownload || Self.isFileURL(url) {
                decisionHandler(.cancel)
                Task { @MainActor in self.model.onDownload?(url) }
                return
            }
            // Known ad host: never navigate there.
            if BrowserModel.isAdHost(url.host) {
                decisionHandler(.cancel); return
            }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let fromMainFrame = navigationAction.sourceFrame.isMainFrame
            if isMainFrame, !userTapped,
               navigationAction.navigationType == .other {
                let crossSite = !Self.sameSite(url.host,
                                               webView.url?.host ?? lastMainHost)
                // An ad iframe navigating the whole page away.
                if crossSite, !fromMainFrame {
                    decisionHandler(.cancel); return
                }
                // JS/meta redirect to another site right after a
                // tap = the romsfun popunder bounce. The real
                // download flow either stays on-site or lands on
                // a file (handled above). User can still type or
                // tap any link deliberately.
                if crossSite,
                   Date().timeIntervalSince(lastUserTapAt) < 2.5 {
                    decisionHandler(.cancel); return
                }
            }
            if isMainFrame { lastMainHost = url.host }
            decisionHandler(.allow)
        }

        /// Server says "attachment" or a type WebKit cannot show:
        /// that response IS the file — download it in background.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let http = navigationResponse.response as? HTTPURLResponse
            let disposition = http?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
            let mime = (navigationResponse.response.mimeType ?? "").lowercased()
            let fileMime = mime == "application/octet-stream"
                || mime.contains("iso9660") || mime.contains("x-iso")
                || mime == "application/x-msdownload"
                || mime == "application/vnd.android.package-archive"
            if !navigationResponse.canShowMIMEType || fileMime
                || disposition.lowercased().contains("attachment") {
                decisionHandler(.cancel)
                if let url = navigationResponse.response.url {
                    Task { @MainActor in self.model.onDownload?(url) }
                }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            Task { @MainActor in self.model.syncState() }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                self.model.loadError = nil
                self.model.syncState()
                self.model.scanLinks()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            report(error)
        }

        /// The commonest silent freeze: provisional failure (no net,
        /// DNS, TLS) never reached didFail, so the spinner spun
        /// forever with no message. Now: clear Arabic + retry.
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            report(error)
        }

        private func report(_ error: Error) {
            let ns = error as NSError
            // Cancelled = user tapped a download / stopped: not an error.
            guard ns.code != NSURLErrorCancelled else { return }
            let message: String
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                message = "لا اتصال بالنت — تحقق وارجع حاول"
            case NSURLErrorTimedOut:
                message = "الموقع تأخر هواي وما رد"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                message = "ما لكيت هذا الموقع — تحقق من الرابط"
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateUntrusted:
                message = "اتصال الموقع مو آمن، وقفته لحمايتك"
            default:
                message = "ما انفتحت الصفحة — حاول مرة ثانية"
            }
            Task { @MainActor in
                self.model.loadError = message
                self.model.syncState()
            }
        }

        /// JS alert/confirm: without these, sites that call them
        /// freeze silently — a classic in-app-browser defect.
        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            Task { @MainActor in
                self.model.jsDialog = BrowserModel.JSDialog(
                    message: message, isConfirm: false) { _ in completionHandler() }
            }
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            Task { @MainActor in
                self.model.jsDialog = BrowserModel.JSDialog(
                    message: message, isConfirm: true, completion: completionHandler)
            }
        }

        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        /// New-window requests: a real tapped target=_blank link
        /// loads here; a script-opened window (popunder — the
        /// romsfun ad bounce) is dropped, unless it IS the file.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let url = navigationAction.request.url else { return nil }
            if navigationAction.shouldPerformDownload || Self.isFileURL(url) {
                Task { @MainActor in self.model.onDownload?(url) }
                return nil
            }
            if BrowserModel.isAdHost(url.host) { return nil }
            let tapped = navigationAction.navigationType == .linkActivated
            if tapped || Self.sameSite(url.host, webView.url?.host) {
                webView.load(URLRequest(url: url))
            }
            // else: popunder — silently dropped, page stays put.
            return nil
        }

        /// Long-press a link: OUR menu, «نزّل هذا الملف» first —
        /// the system menu had no download option at all.
        func webView(_ webView: WKWebView,
                     contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                     completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
            guard let url = elementInfo.linkURL else {
                completionHandler(nil); return
            }
            let model = self.model
            let config = UIContextMenuConfiguration(
                identifier: nil, previewProvider: nil) { _ in
                let download = UIAction(
                    title: "نزّل هذا الملف",
                    image: UIImage(systemName: "arrow.down.circle.fill")) { _ in
                    Task { @MainActor in model.onDownload?(url) }
                }
                let open = UIAction(
                    title: "افتح",
                    image: UIImage(systemName: "safari")) { _ in
                    webView.load(URLRequest(url: url))
                }
                let copy = UIAction(
                    title: "انسخ الرابط",
                    image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = url.absoluteString
                }
                let share = UIAction(
                    title: "مشاركة",
                    image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    let sheet = UIActivityViewController(
                        activityItems: [url], applicationActivities: nil)
                    var top = webView.window?.rootViewController
                    while let presented = top?.presentedViewController {
                        top = presented
                    }
                    sheet.popoverPresentationController?.sourceView = webView
                    top?.present(sheet, animated: true)
                }
                return UIMenu(title: url.host ?? "",
                              children: [download, open, copy, share])
            }
            completionHandler(config)
        }
    }
}

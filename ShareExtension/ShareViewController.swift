import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Share Extension: receives photos/videos/files from other apps, copies
/// them into the App Group inbox, and starts the shared background upload
/// engine. The extension process can die right after — background tasks
/// keep running and the host app receives their completion events.
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.extensionContext = extensionContext
        let root = ShareView(model: model)
            .environment(\.layoutDirection, .rightToLeft)
            .environment(\.locale, Locale(identifier: "ar"))
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await model.load(from: extensionContext) }
    }
}

@MainActor
final class ShareModel: ObservableObject {
    @Published var items: [UploadItem] = []
    @Published var isLoading = true
    @Published var isStarting = false
    @Published var folder: String = KeychainStore.folder
    @Published var importError: String?
    var extensionContext: NSExtensionContext?
    private var cancelled = false

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    var isConfigured: Bool { KeychainStore.isConfigured }

    func load(from context: NSExtensionContext?) async {
        defer { isLoading = false }
        guard let inputItems = context?.inputItems as? [NSExtensionItem] else { return }
        let providers = inputItems.flatMap { $0.attachments ?? [] }
        for provider in providers {
            if cancelled { return }
            let result = await importProvider(provider)
            if let item = result.item {
                items.append(item)
            } else if let message = result.error {
                importError = message
            }
        }
    }

    /// Copy one attachment into the shared inbox. The temporary URL from
    /// loadFileRepresentation is only valid inside its completion handler,
    /// so the copy happens there (streaming, flat memory — extension
    /// memory limit is tight).
    private func importProvider(_ provider: NSItemProvider) async
        -> (item: UploadItem?, error: String?) {
        let typeIdentifier = provider.registeredTypeIdentifiers.first { identifier in
            guard let type = UTType(identifier) else { return false }
            return type.conforms(to: .item) || type.conforms(to: .data)
        } ?? UTType.item.identifier

        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                guard let url else {
                    continuation.resume(returning: (nil, error?.localizedDescription
                        ?? "تعذّر قراءة الملف المشارك."))
                    return
                }
                do {
                    let item = try QueueStore.importFile(from: url,
                                                         folder: KeychainStore.folder)
                    continuation.resume(returning: (item, nil))
                } catch {
                    continuation.resume(returning: (nil, APIClient.friendly(error)))
                }
            }
        }
    }

    func upload() {
        guard !items.isEmpty, !isStarting else { return }
        isStarting = true
        var toUpload = items
        for index in toUpload.indices { toUpload[index].folder = folder }
        KeychainStore.folder = folder

        guard isConfigured else {
            // No credentials yet: persist to the queue only. The app picks
            // the files up after first-run setup instead of failing them.
            var queue = QueueStore.load()
            queue.append(contentsOf: toUpload)
            QueueStore.save(queue)
            finish()
            return
        }

        let engine = UploadEngine.shared
        engine.enqueue(toUpload)
        // Give the engine a chance to create the background tasks before
        // this process goes away. If it takes too long (slow init/status),
        // the persisted queue still resumes when the app next opens.
        Task {
            let ids = Set(toUpload.map(\.id))
            // Wait until EVERY item left .queued (hashing/init can
            // take a while for large videos), then give the engine a
            // moment to create the background tasks. Finishing on the
            // first .uploading could kill this process before the
            // remaining items ever got a background task; the queue
            // would then stall until the app is opened.
            for _ in 0..<300 {
                let states = engine.items.filter { ids.contains($0.id) }
                    .map(\.state)
                let settled = states.allSatisfy {
                    $0 == .uploading || $0 == .done || $0 == .failed
                        || $0 == .duplicate || $0 == .paused
                }
                if settled && !states.isEmpty {
                    try? await Task.sleep(for: .seconds(2))
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            finish()
        }
    }

    func cancel() {
        cancelled = true
        for item in items {
            if let url = item.localURL { try? FileManager.default.removeItem(at: url) }
        }
        extensionContext?.cancelRequest(
            withError: NSError(domain: "me.devrafi.rafidrive.share", code: 0))
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(LinearGradient.rafiGradient)

            if model.isLoading {
                ProgressView("يجهّز الملفات…")
            } else if model.items.isEmpty {
                Text("لا ملفات صالحة")
                    .font(.headline)
                if let importError = model.importError {
                    Text(importError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            } else {
                Text("\(model.items.count) ملف · \(ByteFormat.string(model.totalSize))")
                    .font(.headline)
                if !model.isConfigured {
                    Text("افتح التطبيق وأدخل الرابط والتوكن أولاً — ستُحفظ الملفات بالقائمة")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    TextField("المجلد (اختياري)", text: $model.folder)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5),
                            in: RoundedRectangle(cornerRadius: 14))
            }

            HStack(spacing: 12) {
                Button("إلغاء") { model.cancel() }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                Button {
                    model.upload()
                } label: {
                    if model.isStarting {
                        ProgressView()
                    } else {
                        Label("رفع", systemImage: "arrow.up")
                    }
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .disabled(model.items.isEmpty || model.isLoading || model.isStarting)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AuroraBackground())
        .tint(Color.rafiViolet)
    }
}

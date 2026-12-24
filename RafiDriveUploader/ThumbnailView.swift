import AVFoundation
import ImageIO
import SwiftUI
import UIKit

/// Local thumbnail for a queue item (Immich/Google Photos pattern): the
/// real photo/video frame instead of a generic icon. Generated once from
/// the inbox file, cached on disk under storageBase/Thumbs so it survives
/// the local file being deleted after a successful upload.
struct ThumbnailView: View {
    let item: UploadItem
    @State private var image: UIImage?

    /// Decoded thumbs in memory: rows scrolling back into view used
    /// to re-read and re-decode the disk cache every appearance.
    private static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 200
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    init(item: UploadItem) {
        self.item = item
        _image = State(initialValue: Self.memoryCache.object(
            forKey: item.id.uuidString as NSString))
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: fallbackIcon)
                        .foregroundStyle(item.state == .failed ? Color.red : Color.rafiAccent)
                }
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottomTrailing) {
            if isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(3)
            }
        }
        .task(id: item.id) { await load() }
    }

    private var ext: String {
        URL(fileURLWithPath: item.name).pathExtension.lowercased()
    }
    private var isVideo: Bool { ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext) }
    private var isImage: Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "bmp"].contains(ext)
    }
    private var fallbackIcon: String {
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp": return "photo.fill"
        case "mov", "mp4", "m4v", "avi", "mkv": return "video.fill"
        case "mp3", "m4a", "wav", "aac": return "music.note"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox.fill"
        case "pdf": return "doc.richtext.fill"
        default: return "doc.fill"
        }
    }

    private static let thumbsDir: URL = {
        let dir = SharedConstants.storageBaseURL
            .appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var cacheURL: URL {
        Self.thumbsDir.appendingPathComponent("\(item.id.uuidString).jpg")
    }

    private func load() async {
        guard image == nil, isImage || isVideo else { return }
        let cache = cacheURL
        let key = item.id.uuidString as NSString
        // Disk-cache decode off the main thread, display-ready.
        if let cached = await Task.detached(priority: .utility, operation: {
            UIImage(contentsOfFile: cache.path)?.preparingForDisplay()
        }).value {
            Self.memoryCache.setObject(cached, forKey: key)
            image = cached
            return
        }
        guard let source = item.localURL,
              FileManager.default.fileExists(atPath: source.path) else { return }
        let generated = await Task.detached(priority: .utility) { () -> UIImage? in
            if isVideo { return Self.videoFrame(source) }
            return Self.downsampled(source, maxPixel: 192)
        }.value
        guard let generated else { return }
        if let jpeg = generated.jpegData(compressionQuality: 0.8) {
            try? jpeg.write(to: cache, options: .atomic)
        }
        Self.memoryCache.setObject(generated, forKey: key)
        image = generated
    }

    /// ImageIO thumbnail: decodes only the small version, flat memory even
    /// for 48MP HEIC originals.
    private nonisolated static func downsampled(_ url: URL, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cg)
    }

    private nonisolated static func videoFrame(_ url: URL) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 192, height: 192)
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cg = try? generator.copyCGImage(at: time, actualTime: nil)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

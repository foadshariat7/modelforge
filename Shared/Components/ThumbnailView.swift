import AppKit
import AVFoundation
import ImageIO
import SwiftUI

/// Downsampled thumbnails of images (and of a video's first frame), decoded off the main thread and cached.
/// Full-size generations can be several megabytes; grids only need a few hundred pixels.
nonisolated final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()

    init() {
        cache.countLimit = 600
    }

    func cached(_ url: URL, maxPixels: Int) -> NSImage? {
        cache.object(forKey: key(url, maxPixels))
    }

    func thumbnail(for url: URL, maxPixels: Int) async -> NSImage? {
        if let hit = cached(url, maxPixels: maxPixels) { return hit }
        if Self.isVideo(url) {
            let image = await Self.videoFrame(url, maxPixels: maxPixels)
            if let image { cache.setObject(image, forKey: key(url, maxPixels)) }
            return image
        }
        let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }.value
        if let image { cache.setObject(image, forKey: key(url, maxPixels)) }
        return image
    }

    static func isVideo(_ url: URL) -> Bool { ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) }

    private static func videoFrame(_ url: URL, maxPixels: Int) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        guard let (cgImage, _) = try? await generator.image(at: .zero) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    func remove(_ url: URL) {
        for size in [160, 400, 1600] { cache.removeObject(forKey: key(url, size)) }
    }

    private func key(_ url: URL, _ maxPixels: Int) -> NSString { "\(maxPixels)|\(url.path)" as NSString }
}

/// An image file shown as a thumbnail, with a placeholder while it decodes.
struct ThumbnailView: View {
    let url: URL?
    var maxPixels = 400
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image, contentMode == .fill {
                // Fill the proposed frame and crop, without growing past it (non-square images).
                Color.clear
                    .overlay { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                    .clipped()
            } else if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay { Image(systemName: "photo").foregroundStyle(.tertiary) }
            }
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            image = ThumbnailCache.shared.cached(url, maxPixels: maxPixels)
            if image == nil { image = await ThumbnailCache.shared.thumbnail(for: url, maxPixels: maxPixels) }
        }
    }
}

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reading frames out of clips, and the exports built on that (Phase 6): source clips for video to
/// video, GIF export and frame extraction. AVFoundation and ImageIO only; no new dependencies.
nonisolated enum VideoFrames {
    enum FrameError: LocalizedError, Equatable {
        case unreadable(String)
        case empty
        case tooLarge(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): return "\u{201C}\(name)\u{201D} couldn\u{2019}t be read as a video."
            case .empty: return "The video has no frames."
            case .tooLarge(let detail): return detail
            }
        }
    }

    /// Length, size and frame rate of a clip.
    struct Info: Equatable, Sendable {
        var seconds: Double
        var width: Int
        var height: Int
        var fps: Double
        var frameCount: Int { max(1, Int((seconds * fps).rounded())) }
    }

    static func info(_ url: URL) async throws -> Info {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw FrameError.unreadable(url.lastPathComponent) }
        let (size, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let oriented = size.applying(transform)
        let duration = try await asset.load(.duration)
        return Info(seconds: max(0, duration.seconds), width: Int(abs(oriented.width)), height: Int(abs(oriented.height)),
                    fps: rate > 0 ? Double(rate) : 24)
    }

    /// `count` frames sampled at `fps` from the start (or evenly over the clip when it's shorter),
    /// scaled to exactly `width` × `height`, cropped to keep their shape.
    static func frames(_ url: URL, count: Int, fps: Double, width: Int, height: Int,
                       cancellation: CancellationFlag? = nil) async throws -> [CGImage] {
        let info = try await info(url)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let wanted = max(1, count)
        let step = info.seconds >= Double(wanted - 1) / fps ? 1 / fps : info.seconds / Double(max(1, wanted - 1))
        var images: [CGImage] = []
        for index in 0..<wanted {
            if cancellation?.isSet == true { throw CancellationError() }
            let time = CMTime(seconds: min(Double(index) * step, max(0, info.seconds - 0.001)), preferredTimescale: 600)
            let (image, _) = try await generator.image(at: time)
            images.append(fill(image, width: width, height: height))
        }
        guard !images.isEmpty else { throw FrameError.empty }
        return images
    }

    /// Writes frames as raw 8-bit RGB (frames × height × width × 3), the layout the engine reads.
    static func writeRaw(_ images: [CGImage], width: Int, height: Int, to url: URL) throws {
        var data = Data(capacity: images.count * width * height * 3)
        for image in images {
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var rgb = [UInt8](repeating: 0, count: width * height * 3)
            for pixel in 0..<(width * height) {
                rgb[pixel * 3] = rgba[pixel * 4]
                rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
                rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
            }
            data.append(contentsOf: rgb)
        }
        try data.write(to: url)
    }

    /// Scales to cover `width` × `height` and crops the middle.
    static func fill(_ image: CGImage, width: Int, height: Int) -> CGImage {
        guard image.width != width || image.height != height else { return image }
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let drawn = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (Double(width) - drawn.width) / 2, y: (Double(height) - drawn.height) / 2,
                                       width: drawn.width, height: drawn.height))
        return context.makeImage() ?? image
    }

    // MARK: Exports

    struct GIFOptions: Equatable, Sendable {
        /// Output width in pixels (height keeps the shape).
        var width = 480
        var fps = 12.0
        /// Seconds from the start; nil: the whole clip.
        var maxSeconds: Double?
    }

    /// Bytes a GIF with these options will roughly take (for a warning before exporting).
    static func estimatedGIFBytes(_ info: Info, options: GIFOptions) -> Int {
        let height = Double(options.width) * Double(info.height) / Double(max(1, info.width))
        let seconds = min(info.seconds, options.maxSeconds ?? info.seconds)
        // Measured: about 0.35 bytes per pixel per frame for generated footage.
        return Int(Double(options.width) * height * 0.35 * max(1, seconds * options.fps))
    }

    /// A looping GIF next to nothing else: writes `output` (never the source). Returns it.
    @discardableResult
    static func exportGIF(_ source: URL, to output: URL, options: GIFOptions = GIFOptions(),
                          cancellation: CancellationFlag? = nil) async throws -> URL {
        let info = try await info(source)
        let width = max(16, min(options.width, info.width))
        let height = max(16, Int((Double(width) * Double(info.height) / Double(max(1, info.width))).rounded()))
        let seconds = min(info.seconds, options.maxSeconds ?? info.seconds)
        let count = max(1, Int((seconds * options.fps).rounded()))
        let images = try await frames(source, count: count, fps: options.fps, width: width, height: height, cancellation: cancellation)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, images.count, nil) else {
            throw FrameError.unreadable(output.lastPathComponent)
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let delay = 1 / options.fps
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]]
        for image in images {
            if cancellation?.isSet == true { throw CancellationError() }
            CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: output)
            throw FrameError.unreadable(output.lastPathComponent)
        }
        return output
    }

    /// Every `every`-th frame as PNG files in `folder` (created), named `<stem>-0001.png`…
    @discardableResult
    static func extractFrames(_ source: URL, to folder: URL, every: Int = 1, cancellation: CancellationFlag? = nil) async throws -> [URL] {
        let info = try await info(source)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = source.deletingPathExtension().lastPathComponent
        let step = max(1, every)
        let count = (info.frameCount + step - 1) / step
        let images = try await frames(source, count: count, fps: info.fps / Double(step), width: info.width, height: info.height,
                                      cancellation: cancellation)
        var files: [URL] = []
        for (index, image) in images.enumerated() {
            if cancellation?.isSet == true { throw CancellationError() }
            let url = folder.appendingPathComponent(String(format: "%@-%04d.png", stem, index * step + 1))
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { files.append(url) }
        }
        return files
    }

    /// A file name next to `source` that doesn't exist yet: "clip.gif", "clip 2.gif"…
    static func unusedURL(next source: URL, extension ext: String, suffix: String = "") -> URL {
        let folder = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent + suffix
        var candidate = folder.appendingPathComponent(stem).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(stem) \(index)").appendingPathExtension(ext)
            index += 1
        }
        return candidate
    }
}

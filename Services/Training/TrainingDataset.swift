import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Finds, checks and prepares training images.
///
/// - **Scan**: any image macOS can read (JPEG, PNG, HEIC, WebP, TIFF…), from a
///   folder or a list of files. A caption next to an image (`photo.txt` for
///   `photo.jpg`, as most training tools use) is picked up automatically.
/// - **Check**: enough pictures, big enough, not duplicated.
/// - **Prepare**: each picture is converted to PNG, turned upright (EXIF) and
///   scaled so its short side is the training resolution, inside the run's own
///   folder. Training then never depends on the originals, which may move.
///   The final square crop is centered and done by the trainer.
nonisolated enum TrainingDataset {
    struct Candidate: Hashable, Identifiable, Sendable {
        var url: URL
        var pixelWidth: Int
        var pixelHeight: Int
        var caption: String
        var id: URL { url }
        var shortSide: Int { min(pixelWidth, pixelHeight) }
    }

    struct Scan: Sendable {
        var candidates: [Candidate]
        /// Files that aren't images macOS can read.
        var unreadable: [URL]
        var duplicates: Int
    }

    enum Severity: Int, Comparable, Sendable {
        case info, warning, blocking
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    struct Issue: Hashable, Sendable {
        var severity: Severity
        var message: String
    }

    static let minimumImages = 4
    static let recommendedImages = 10...60
    static let maximumImages = 1000
    /// Images smaller than this are left out (they'd teach mostly blur).
    static let minimumShortSide = 256
    static let captionExtensions = ["txt", "caption"]

    // MARK: Scan

    static func scan(_ urls: [URL]) -> Scan {
        var files: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                let keys: [URLResourceKey] = [.isRegularFileKey]
                let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let file = enumerator?.nextObject() as? URL {
                    if (try? file.resourceValues(forKeys: Set(keys)))?.isRegularFile == true { files.append(file) }
                    if files.count > maximumImages * 3 { break }
                }
            } else {
                files.append(url)
            }
        }
        var candidates: [Candidate] = []
        var unreadable: [URL] = []
        var seen = Set<String>()
        var duplicates = 0
        // Sorted by name without extension, so "photo" comes before "photo copy": of two identical
        // pictures the original (and its caption file) is kept.
        let sorted = files.sorted {
            $0.deletingPathExtension().path.localizedStandardCompare($1.deletingPathExtension().path) == .orderedAscending
        }
        for file in sorted {
            let ext = file.pathExtension.lowercased()
            if captionExtensions.contains(ext) || ext == "json" || ext == "md" { continue }
            guard let size = pixelSize(of: file) else {
                unreadable.append(file)
                continue
            }
            // Same pixel size and byte count: almost certainly the same picture twice.
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let key = "\(size.width)x\(size.height)-\(bytes)"
            if seen.contains(key) { duplicates += 1; continue }
            seen.insert(key)
            candidates.append(Candidate(url: file, pixelWidth: size.width, pixelHeight: size.height, caption: sidecarCaption(for: file) ?? ""))
            if candidates.count >= maximumImages { break }
        }
        return Scan(candidates: candidates, unreadable: unreadable, duplicates: duplicates)
    }

    static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        // EXIF orientations 5–8 are rotated by 90°.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    static func sidecarCaption(for image: URL) -> String? {
        for ext in captionExtensions {
            let url = image.deletingPathExtension().appendingPathExtension(ext)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return String(trimmed.prefix(1000)) }
            }
        }
        return nil
    }

    // MARK: Check

    static func issues(candidates: [Candidate], unreadable: Int, duplicates: Int, resolution: Int, goal: TrainingGoal) -> [Issue] {
        var issues: [Issue] = []
        let usable = candidates.filter { $0.shortSide >= minimumShortSide }
        if usable.count < minimumImages {
            issues.append(Issue(severity: .blocking, message: "Add at least \(minimumImages) pictures (10 to 30 work best). \(usable.count) usable so far."))
        } else if usable.count < recommendedImages.lowerBound {
            issues.append(Issue(severity: .warning, message: "\(usable.count) pictures can work, but 10 to 30 varied ones give much better results."))
        } else if usable.count > recommendedImages.upperBound {
            issues.append(Issue(severity: .info, message: "\(usable.count) pictures: plenty. Training takes longer; the presets add steps to match."))
        }
        let tooSmall = candidates.count - usable.count
        if tooSmall > 0 {
            issues.append(Issue(severity: .warning, message: "\(tooSmall) picture\(tooSmall == 1 ? " is" : "s are") smaller than \(minimumShortSide) px and will be left out."))
        }
        let blurry = usable.filter { $0.shortSide < resolution * 3 / 4 }.count
        if blurry > 0 {
            issues.append(Issue(severity: .warning, message: "\(blurry) picture\(blurry == 1 ? " is" : "s are") smaller than the \(resolution) px training size and will be enlarged, which can teach blur."))
        }
        if unreadable > 0 {
            issues.append(Issue(severity: .info, message: "\(unreadable) file\(unreadable == 1 ? "" : "s") aren\u{2019}t pictures and will be skipped."))
        }
        if duplicates > 0 {
            issues.append(Issue(severity: .info, message: "\(duplicates) duplicate picture\(duplicates == 1 ? "" : "s") skipped."))
        }
        let uncaptioned = usable.filter { $0.caption.trimmingCharacters(in: .whitespaces).isEmpty }.count
        if uncaptioned > 0, uncaptioned < usable.count {
            issues.append(Issue(severity: .info, message: "\(uncaptioned) picture\(uncaptioned == 1 ? " has" : "s have") no caption; they\u{2019}ll be trained with the trigger word only."))
        }
        if goal == .subject, usable.count >= minimumImages {
            issues.append(Issue(severity: .info, message: "For a subject, vary the background, lighting and angle so the LoRA learns the subject, not the scene."))
        }
        return issues
    }

    // MARK: Prepare

    /// Writes upright PNGs (short side = `resolution`, never enlarged) into `folder/dataset`.
    static func prepare(_ candidates: [Candidate], resolution: Int, into folder: URL,
                        progress: @Sendable (Int) -> Void = { _ in }) throws -> [TrainingItem] {
        let dataset = folder.appendingPathComponent("dataset", isDirectory: true)
        try FileManager.default.createDirectory(at: dataset, withIntermediateDirectories: true)
        var items: [TrainingItem] = []
        for (index, candidate) in candidates.enumerated() where candidate.shortSide >= minimumShortSide {
            try Task.checkCancellation()
            let name = String(format: "%04d.png", index + 1)
            let destination = dataset.appendingPathComponent(name)
            let size = try writeResized(candidate.url, shortSide: resolution, to: destination)
            items.append(TrainingItem(id: UUID(), sourcePath: candidate.url.path, preparedPath: "dataset/\(name)",
                                      caption: candidate.caption.trimmingCharacters(in: .whitespacesAndNewlines),
                                      pixelWidth: size.width, pixelHeight: size.height))
            progress(index + 1)
        }
        return items
    }

    enum PrepareError: LocalizedError {
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): return "\u{201C}\(name)\u{201D} couldn\u{2019}t be read. Remove it from the list and try again."
            }
        }
    }

    @discardableResult
    static func writeResized(_ url: URL, shortSide: Int, to destination: URL) throws -> (width: Int, height: Int) {
        guard let size = pixelSize(of: url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw PrepareError.unreadable(url.lastPathComponent) }
        let scale = min(1, Double(shortSide) / Double(min(size.width, size.height)))
        let longSide = Int((Double(max(size.width, size.height)) * scale).rounded())
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, // EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: max(1, longSide),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw PrepareError.unreadable(url.lastPathComponent) }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw PrepareError.unreadable(url.lastPathComponent) }
        return (image.width, image.height)
    }
}

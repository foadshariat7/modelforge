import Foundation
import Observation

/// The small local model that writes captions for training pictures:
/// Salesforce BLIP (large), BSD-3-Clause, 1.9 GB, safetensors only.
///
/// Fetched once on first use, pinned to a commit and checksum-verified, into
/// `Runtime/captioner/<revision>`. It's an engine part, not a Library model.
@MainActor
@Observable
final class CaptionerModel {
    enum State: Equatable {
        case notDownloaded
        case downloading(fraction: Double)
        case ready
        case failed(String)
    }

    nonisolated static let repoID = "Salesforce/blip-image-captioning-large"
    nonisolated static let revision = "353689b859fcf0523410b1806dace5fb46ecdf41"
    nonisolated static let license = LicenseInfo(identifier: "bsd-3-clause", url: URL(string: "https://huggingface.co/Salesforce/blip-image-captioning-large"))
    nonisolated static let files: [ModelFile] = [
        ModelFile(path: "config.json", sizeBytes: 4_597),
        ModelFile(path: "preprocessor_config.json", sizeBytes: 445),
        ModelFile(path: "special_tokens_map.json", sizeBytes: 125),
        ModelFile(path: "tokenizer.json", sizeBytes: 711_396),
        ModelFile(path: "tokenizer_config.json", sizeBytes: 527),
        ModelFile(path: "vocab.txt", sizeBytes: 231_508),
        ModelFile(path: "model.safetensors", sizeBytes: 1_879_014_680,
                  sha256: "ebc867586b8318647dd7b75ef8e52f93f89b98ac7dcbd04d10219d33b9a68c6f"),
    ]
    nonisolated static var totalBytes: UInt64 { files.reduce(0) { $0 + $1.sizeBytes } }

    private(set) var state: State = .notDownloaded
    let folder: URL
    @ObservationIgnored private var task: Task<Void, Never>?

    init(runtimeRoot: URL) {
        folder = runtimeRoot.appendingPathComponent("captioner/\(Self.revision)", isDirectory: true)
        state = isComplete ? .ready : .notDownloaded
    }

    var isComplete: Bool {
        Self.files.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.path).path) }
    }

    /// Starts (or resumes) the download; `ready` when done.
    func download() {
        guard task == nil, !isComplete else {
            if isComplete { state = .ready }
            return
        }
        state = .downloading(fraction: 0)
        let folder = self.folder
        task = Task { [weak self] in
            let counter = ByteCounter()
            let total = Double(Self.totalBytes)
            let ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    self?.state = .downloading(fraction: min(1, Double(counter.current) / total))
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            defer { ticker.cancel() }
            do {
                for file in Self.files {
                    let destination = folder.appendingPathComponent(file.path)
                    counter.add(Int64(FileTransfer.bytesOnDisk(for: destination)))
                    if FileManager.default.fileExists(atPath: destination.path) { continue }
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let spec = FileTransfer.Spec(url: HuggingFaceAPI.resolveURL(repoID: Self.repoID, revision: Self.revision, path: file.path),
                                                 headers: [:], destination: destination, expectedSize: file.sizeBytes, sha256: file.sha256)
                    try await FileTransfer(spec: spec) { counter.add($0) }.run()
                }
                self?.state = .ready
            } catch is CancellationError {
                self?.state = .notDownloaded
            } catch {
                self?.state = .failed(PythonRuntime.friendly(error))
            }
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
    }

    func remove() throws {
        cancel()
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        state = .notDownloaded
    }
}

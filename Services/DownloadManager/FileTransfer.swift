import CryptoKit
import Foundation

/// Downloads one file with resume and SHA-256 verification.
///
/// - Bytes go to `<final>.part` as they arrive; the part file *is* the resume
///   state, so a download survives pause, crash or relaunch.
/// - Resuming sends `Range: bytes=<part size>-`. Hub URLs redirect to freshly
///   signed CDN URLs, so every resume starts from the stable source URL
///   instead of reusing stale resume data.
/// - When a SHA-256 is known, the existing part is hashed first, new bytes are
///   hashed as they stream, and the file is only renamed into place if it matches.
nonisolated final class FileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Spec: Sendable {
        var url: URL
        var headers: [String: String]
        var destination: URL
        var expectedSize: UInt64?
        var sha256: String?
    }

    enum TransferError: LocalizedError, Equatable {
        case checksumMismatch(String)
        case sizeMismatch(expected: UInt64, actual: UInt64)
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch(let file):
                return "\(file) was corrupted during download (checksum mismatch). It will be downloaded again."
            case .sizeMismatch(let expected, let actual):
                return "Downloaded size \(ByteFormatting.string(actual)) doesn\u{2019}t match the expected \(ByteFormatting.string(expected))."
            case .http(let status):
                return ModelSourceError.from(status: status)?.errorDescription ?? "HTTP \(status)"
            }
        }
    }

    /// Called with byte deltas (can be negative when a restart discards a part).
    typealias Progress = @Sendable (Int64) -> Void

    private let spec: Spec
    private let progress: Progress
    private let configuration: URLSessionConfiguration
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1 // serial: hasher and file handle need ordered access
        return queue
    }()

    // Delegate-queue state.
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var written: UInt64 = 0
    private var buffer = Data()
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private static let flushThreshold = 4 * 1024 * 1024

    var partURL: URL { spec.destination.appendingPathExtension("part") }

    init(spec: Spec, configuration: URLSessionConfiguration = .default, progress: @escaping Progress) {
        self.spec = spec
        self.progress = progress
        self.configuration = configuration
    }

    /// Bytes already on disk for this file (finished file or part).
    static func bytesOnDisk(for destination: URL) -> UInt64 {
        let fm = FileManager.default
        for url in [destination, destination.appendingPathExtension("part")] {
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber {
                return size.uint64Value
            }
        }
        return 0
    }

    func run() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: spec.destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Already finished (verified before the rename that created it).
        if let size = fileSize(spec.destination), spec.expectedSize == nil || size == spec.expectedSize {
            if let expected = spec.sha256?.lowercased() {
                let reader = try FileHandle(forReadingFrom: spec.destination)
                defer { try? reader.close() }
                var checksum = SHA256()
                while let chunk = try reader.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty { checksum.update(data: chunk) }
                let actual = checksum.finalize().map { String(format: "%02x", $0) }.joined()
                if actual == expected { return }
                try fm.removeItem(at: spec.destination)
            } else { return }
        }

        var existing = fileSize(partURL) ?? 0
        if let expected = spec.expectedSize, existing > expected {
            try? fm.removeItem(at: partURL)
            progress(-Int64(existing))
            existing = 0
        }
        if spec.sha256 != nil, existing > 0 {
            try hashExistingPart(length: existing)
        }
        written = existing

        if let expected = spec.expectedSize, existing == expected {
            try finish()
            return
        }

        if !fm.fileExists(atPath: partURL.path) { fm.createFile(atPath: partURL.path, contents: nil) }
        handle = try FileHandle(forWritingTo: partURL)
        try handle?.seekToEnd()

        var request = URLRequest(url: spec.url)
        for (key, value) in spec.headers { request.setValue(value, forHTTPHeaderField: key) }
        if existing > 0 { request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.addOperation {
                    self.continuation = continuation
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
        try finish()
    }

    // MARK: URLSessionDataDelegate (serial queue)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(RedirectPolicy.follow(request, from: task.originalRequest))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 206:
            completionHandler(.allow)
        case 200:
            // Server ignored Range: start over from byte 0.
            if written > 0 {
                do {
                    try handle?.truncate(atOffset: 0)
                    progress(-Int64(written))
                    written = 0
                    hasher = SHA256()
                } catch {
                    failure = error
                    completionHandler(.cancel)
                    return
                }
            }
            completionHandler(.allow)
        case 416 where spec.expectedSize == written:
            completionHandler(.cancel) // nothing left to fetch; finish() verifies
            failure = nil
        default:
            failure = TransferError.http(status)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if spec.sha256 != nil { hasher.update(data: data) }
        written += UInt64(data.count)
        progress(Int64(data.count))
        if buffer.count >= Self.flushThreshold { flush() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        flush()
        try? handle?.close()
        handle = nil
        let result: Error?
        if let failure {
            result = failure
        } else if let error = error as? URLError, error.code == .cancelled {
            // Cancelled by us after a 416 (complete) or by task cancellation.
            result = spec.expectedSize == written ? nil : CancellationError()
        } else {
            result = error
        }
        if let result { continuation?.resume(throwing: result) } else { continuation?.resume() }
        continuation = nil
    }

    // MARK: Helpers

    private func flush() {
        guard !buffer.isEmpty else { return }
        do {
            try handle?.write(contentsOf: buffer)
        } catch {
            failure = error
        }
        buffer.removeAll(keepingCapacity: true)
    }

    private func hashExistingPart(length: UInt64) throws {
        let reader = try FileHandle(forReadingFrom: partURL)
        defer { try? reader.close() }
        var remaining = length
        while remaining > 0 {
            let chunk = try reader.read(upToCount: Int(min(remaining, 8 * 1024 * 1024))) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
    }

    private func finish() throws {
        let fm = FileManager.default
        let size = fileSize(partURL) ?? 0
        if let expected = spec.expectedSize, size != expected {
            throw TransferError.sizeMismatch(expected: expected, actual: size)
        }
        if let expectedHash = spec.sha256?.lowercased() {
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if digest != expectedHash {
                try? fm.removeItem(at: partURL)
                progress(-Int64(size))
                throw TransferError.checksumMismatch(spec.destination.lastPathComponent)
            }
        }
        if fm.fileExists(atPath: spec.destination.path) { try fm.removeItem(at: spec.destination) }
        try fm.moveItem(at: partURL, to: spec.destination)
    }

    private func fileSize(_ url: URL) -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value
    }
}

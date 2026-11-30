import Foundation

/// Runs a command-line tool, streaming its output line by line.
nonisolated enum ProcessRunner {
    struct Failure: LocalizedError {
        var command: String
        var exitCode: Int32
        var outputTail: [String]

        var errorDescription: String? {
            let detail = outputTail.suffix(6).joined(separator: "\n")
            return "\(command) failed (exit code \(exitCode)).\n\(detail)"
        }
    }

    /// Runs `executable` and returns when it exits. stdout and stderr are merged
    /// and delivered as lines. Cancelling the calling task terminates the process.
    @discardableResult
    static func run(
        _ executable: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL? = nil,
        onLine: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> [String] {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        let collector = LineCollector(onLine: onLine)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collector.append(data) }
        }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }

        pipe.fileHandleForReading.readabilityHandler = nil
        if let rest = try? pipe.fileHandleForReading.readToEnd() { collector.append(rest) }
        collector.flush()
        try Task.checkCancellation()

        let lines = collector.tail
        guard status == 0 else {
            throw Failure(command: executable.lastPathComponent + " " + (arguments.first ?? ""), exitCode: status, outputTail: lines)
        }
        return lines
    }
}

/// Splits a byte stream into lines and keeps the last few hundred.
nonisolated final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []
    private let onLine: @Sendable (String) -> Void
    private let limit: Int

    init(limit: Int = 300, onLine: @escaping @Sendable (String) -> Void) {
        self.limit = limit
        self.onLine = onLine
    }

    func append(_ data: Data) {
        var emitted: [String] = []
        lock.withLock {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                lines.append(line)
                if lines.count > limit { lines.removeFirst(lines.count - limit) }
                emitted.append(line)
            }
        }
        emitted.forEach(onLine)
    }

    func flush() {
        let rest: String? = lock.withLock {
            defer { buffer.removeAll() }
            let text = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { lines.append(text) }
            return text.isEmpty ? nil : text
        }
        if let rest { onLine(rest) }
    }

    var tail: [String] { lock.withLock { lines } }
}

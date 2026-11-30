import Darwin
import Foundation
import os

/// Errors from the worker process, mapped from its stable error codes.
nonisolated enum WorkerError: LocalizedError, Equatable, Sendable {
    case notRunning
    case startupTimedOut
    /// The process exited unexpectedly (crash, killed by the system for memory, …).
    case exited(status: Int32, details: String)
    case remote(code: String, message: String)
    case invalidMessage(String)

    var code: String? { if case .remote(let code, _) = self { return code } else { return nil } }

    var errorDescription: String? {
        switch self {
        case .notRunning: return "The image engine isn\u{2019}t running."
        case .startupTimedOut: return "The image engine took too long to start."
        case .exited(let status, let details):
            return "The image engine stopped unexpectedly (code \(status)). \(details)"
        case .remote(_, let message): return message
        case .invalidMessage(let message): return "Unexpected message from the image engine: \(message)"
        }
    }
}

/// Runs a Python worker and talks to it with newline-delimited JSON-RPC.
///
/// - Requests get increasing ids; responses complete the matching call.
/// - Notifications carrying a `request_id` (progress) go to that call's handler;
///   `log` notifications go to the unified log.
/// - If the process exits, every pending call fails with `.exited` and the
///   tail of stderr, so crashes surface as clear errors instead of hangs.
nonisolated final class PythonWorkerClient: @unchecked Sendable {
    typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue) -> Void

    private struct Pending {
        var continuation: CheckedContinuation<JSONValue, Error>
        var onNotification: NotificationHandler?
    }

    private let python: URL
    private let script: URL
    private let environment: [String: String]
    private let logURL: URL?
    private let logger = Logger(subsystem: "app.modelforge", category: "worker")

    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var nextID = 1
    private var pending: [Int: Pending] = [:]
    private var ready: CheckedContinuation<Void, Error>?
    private var stderrTail: [String] = []
    private var logHandle: FileHandle?

    init(python: URL, script: URL, environment: [String: String], logURL: URL? = nil) {
        self.python = python
        self.script = script
        self.environment = environment
        self.logURL = logURL
    }

    var processIdentifier: Int32? { lock.withLock { process?.isRunning == true ? process?.processIdentifier : nil } }
    var isRunning: Bool { processIdentifier != nil }

    // MARK: Lifecycle

    /// Launches the worker and waits for its `ready` notification.
    func start(timeout: Duration = .seconds(60)) async throws {
        if isRunning { return }
        let process = Process()
        process.executableURL = python
        // -s: ignore user site-packages; -B: no .pyc files; -u: unbuffered.
        process.arguments = ["-s", "-B", "-u", script.path]
        process.environment = environment
        process.currentDirectoryURL = script.deletingLastPathComponent()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        if let logURL {
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            logHandle = try? FileHandle(forWritingTo: logURL)
        }

        let stdoutLines = LineCollector(limit: 1) { [weak self] line in self?.receive(line) }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { stdoutLines.append(data) }
        }
        let stderrLines = LineCollector(limit: 1) { [weak self] line in self?.receiveStderr(line) }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { stderrLines.append(data) }
        }
        process.terminationHandler = { [weak self] finished in
            self?.terminated(status: finished.terminationStatus)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    self.lock.withLock {
                        self.ready = continuation
                        self.process = process
                        self.stdin = input.fileHandleForWriting
                        self.stderrTail = []
                    }
                    do {
                        try process.run()
                    } catch {
                        let pending = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                            defer { self.ready = nil; self.process = nil }
                            return self.ready
                        }
                        pending?.resume(throwing: error)
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw WorkerError.startupTimedOut
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                self.stop()
                throw error
            }
        }
    }

    /// Ends the worker. Closing stdin makes it exit on its own; terminate is the fallback.
    func stop() {
        let (process, input) = lock.withLock { (self.process, self.stdin) }
        try? input?.close()
        if let process, process.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    // MARK: Calls

    /// Sends a request and waits for its response. Progress notifications for
    /// this request are delivered to `onNotification` while it runs.
    @discardableResult
    func call(_ method: String, _ params: JSONValue = [:], onNotification: NotificationHandler? = nil) async throws -> JSONValue {
        let id: Int = lock.withLock { defer { nextID += 1 }; return nextID }
        return try await withCheckedThrowingContinuation { continuation in
            let input: FileHandle? = lock.withLock {
                guard process?.isRunning == true else { return nil }
                pending[id] = Pending(continuation: continuation, onNotification: onNotification)
                return stdin
            }
            guard let input else {
                continuation.resume(throwing: WorkerError.notRunning)
                return
            }
            do {
                let message: JSONValue = ["id": .number(Double(id)), "method": .string(method), "params": params]
                var data = try JSONEncoder().encode(message)
                data.append(0x0A)
                try input.write(contentsOf: data)
            } catch {
                let failed = lock.withLock { pending.removeValue(forKey: id) }
                failed?.continuation.resume(throwing: error)
            }
        }
    }

    /// The id the next call will use (lets callers cancel a request they're about to send).
    var upcomingRequestID: Int { lock.withLock { nextID } }

    /// Asks the worker to stop request `id` at its next checkpoint.
    func cancel(requestID: Int) {
        Task { try? await call("cancel", ["request_id": .number(Double(requestID))]) }
    }

    /// Physical memory footprint of the worker (includes GPU allocations on Apple silicon).
    func memoryFootprint() -> UInt64? {
        guard let pid = processIdentifier else { return nil }
        return ProcessMemory.footprint(pid: pid)
    }

    // MARK: Incoming

    private func receive(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            logger.warning("Non-protocol stdout: \(line, privacy: .public)")
            return
        }
        if let id = message["id"]?.int {
            let entry = lock.withLock { pending.removeValue(forKey: id) }
            guard let entry else { return }
            if let error = message["error"] {
                entry.continuation.resume(throwing: WorkerError.remote(code: error["code"]?.string ?? "error",
                                                                      message: error["message"]?.string ?? "Unknown error"))
            } else {
                entry.continuation.resume(returning: message["result"] ?? .null)
            }
            return
        }
        guard let method = message["method"]?.string else { return }
        let params = message["params"] ?? .null
        switch method {
        case "ready":
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                defer { ready = nil }
                return ready
            }
            continuation?.resume()
        case "log":
            let text = params["message"]?.string ?? ""
            logger.info("\(text, privacy: .public)")
            writeLog("[log] " + text)
        default:
            if let requestID = params["request_id"]?.int {
                let handler = lock.withLock { pending[requestID]?.onNotification }
                handler?(method, params)
            }
        }
    }

    private func receiveStderr(_ line: String) {
        lock.withLock {
            stderrTail.append(line)
            if stderrTail.count > 40 { stderrTail.removeFirst(stderrTail.count - 40) }
        }
        writeLog(line)
    }

    private func terminated(status: Int32) {
        let (waiting, startup, tail) = lock.withLock { () -> ([Pending], CheckedContinuation<Void, Error>?, [String]) in
            defer {
                pending = [:]
                ready = nil
                process = nil
                stdin = nil
            }
            return (Array(pending.values), ready, stderrTail)
        }
        let details = Self.summarize(tail, status: status)
        let error = WorkerError.exited(status: status, details: details)
        startup?.resume(throwing: error)
        waiting.forEach { $0.continuation.resume(throwing: error) }
        writeLog("[exited \(status)]")
        try? logHandle?.close()
        logHandle = nil
    }

    private func writeLog(_ line: String) {
        guard let logHandle else { return }
        try? logHandle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The most useful line from stderr: the last exception, or a memory kill hint.
    static func summarize(_ tail: [String], status: Int32) -> String {
        if status == 9 || status == 137 {
            return "macOS stopped it, most likely because the Mac ran out of memory. Try a smaller size or a lower-memory model."
        }
        if let error = tail.last(where: { $0.contains("Error") || $0.contains("Exception") }) { return error }
        return tail.last ?? ""
    }
}

/// Reads another process's memory footprint (what Activity Monitor calls "Memory").
nonisolated enum ProcessMemory {
    static func footprint(pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }
}

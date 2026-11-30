import Foundation
import Observation
import SwiftData

/// Thread-safe byte counter shared between transfer delegates and the UI sampler.
nonisolated final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0

    func add(_ delta: Int64) { lock.withLock { value += delta } }
    func set(_ newValue: Int64) { lock.withLock { value = newValue } }
    var current: Int64 { lock.withLock { value } }
}

/// Queues, runs, pauses and resumes model downloads.
///
/// - Up to `maxConcurrentJobs` models download at once, each with up to
///   `maxConcurrentFilesPerJob` files in parallel.
/// - Progress is sampled twice a second (not per network chunk) to compute
///   speed (smoothed) and ETA without flooding SwiftUI with updates.
/// - Jobs are persisted as `DownloadRecord`s; partial data lives in `.part`
///   files, so everything resumes after quitting or a crash.
@Observable
final class DownloadManager {
    @Observable
    final class Job: Identifiable {
        enum State: Equatable {
            case queued, running, paused, completed
            case failed(String)

            var isActive: Bool { self == .queued || self == .running }
        }

        let id: UUID
        let request: DownloadRequest
        var state: State = .queued
        /// Bytes present on disk (downloaded, resumed or reused from the HF cache).
        var completedBytes: Int64 = 0
        var bytesPerSecond: Double = 0
        /// Bytes linked from the Hugging Face cache instead of downloaded.
        var reusedBytes: Int64 = 0

        @ObservationIgnored let counter = ByteCounter()
        @ObservationIgnored var task: Task<Void, Never>?
        @ObservationIgnored var lastSample: (date: Date, bytes: Int64)?

        init(request: DownloadRequest) {
            self.id = request.id
            self.request = request
        }

        var totalBytes: Int64 { Int64(request.totalBytes) }
        var fraction: Double { totalBytes > 0 ? min(1, Double(completedBytes) / Double(totalBytes)) : 0 }

        var secondsRemaining: Double? {
            guard state == .running, bytesPerSecond > 1 else { return nil }
            return Double(max(0, totalBytes - completedBytes)) / bytesPerSecond
        }
    }

    private(set) var jobs: [Job] = []

    @ObservationIgnored private let library: ModelLibrary
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let sources: @MainActor (ModelSourceKind) -> (any ModelSource)?
    @ObservationIgnored private let sessionConfiguration: URLSessionConfiguration
    @ObservationIgnored private var sampler: Task<Void, Never>?
    @ObservationIgnored private var sleepActivity: NSObjectProtocol?
    @ObservationIgnored var cache = HuggingFaceCache()

    var maxConcurrentJobs = 2
    var maxConcurrentFilesPerJob = 3
    nonisolated static let maxAttemptsPerFile = 3

    init(
        library: ModelLibrary,
        settings: AppSettings,
        sessionConfiguration: URLSessionConfiguration = .default,
        sources: @escaping @MainActor (ModelSourceKind) -> (any ModelSource)?
    ) {
        self.library = library
        self.settings = settings
        self.sessionConfiguration = sessionConfiguration
        self.sources = sources
    }

    // MARK: Queries

    var activeJobs: [Job] { jobs.filter { $0.state.isActive } }

    func job(forInstalledID id: String) -> Job? {
        jobs.first { $0.request.installedID == id && $0.state != .completed }
    }

    /// Disk-space check for a new download on its destination volume.
    func spaceCheck(for request: DownloadRequest) -> (DiskSpaceCheck, available: UInt64) {
        let alreadyOnDisk = request.files.reduce(UInt64(0)) {
            $0 + FileTransfer.bytesOnDisk(for: request.destination.appendingPathComponent($1.path))
        }
        let required = request.totalBytes > alreadyOnDisk ? request.totalBytes - alreadyOnDisk : 0
        let available = HardwareInfoService.storageVolume(for: request.destination)?.availableBytes ?? 0
        return (DiskSpaceCheck.evaluate(requiredBytes: required, availableBytes: available), available)
    }

    /// Bytes of `request` already in the Hugging Face cache (shown before download).
    func reusableBytes(for request: DownloadRequest) -> UInt64 {
        guard settings.reuseHuggingFaceCache, request.descriptor.source == .huggingFace else { return 0 }
        return request.files.reduce(0) { total, file in
            cache.cachedFile(repoID: request.descriptor.sourceID, revision: request.descriptor.revision, file: file) != nil
                ? total + file.sizeBytes : total
        }
    }

    // MARK: Commands

    func enqueue(_ request: DownloadRequest) {
        guard job(forInstalledID: request.installedID) == nil else { return }
        library.context.insert(DownloadRecord(request: request))
        try? library.context.save()
        let job = Job(request: request)
        job.completedBytes = Int64(bytesOnDisk(request))
        jobs.append(job)
        schedule()
    }

    func pause(_ job: Job) {
        guard job.state.isActive else { return }
        job.state = .paused
        job.task?.cancel()
        job.task = nil
        record(for: job)?.isPaused = true
        try? library.context.save()
        schedule()
    }

    func resume(_ job: Job) {
        guard job.state == .paused || isFailed(job) else { return }
        job.state = .queued
        record(for: job)?.isPaused = false
        record(for: job)?.errorMessage = nil
        try? library.context.save()
        schedule()
    }

    /// Stops the download and deletes its partial files.
    func cancel(_ job: Job) {
        job.task?.cancel()
        job.task = nil
        jobs.removeAll { $0.id == job.id }
        if let record = record(for: job) { library.context.delete(record) }
        try? library.context.save()
        let request = job.request
        if request.replacesInstalledID == nil {
            try? FileManager.default.removeItem(at: request.destination)
        } else {
            for file in request.files {
                try? FileManager.default.removeItem(at: request.destination.appendingPathComponent(file.path).appendingPathExtension("part"))
            }
        }
        schedule()
    }

    /// Removes finished jobs from the list.
    func clearCompleted() {
        jobs.removeAll { $0.state == .completed }
    }

    /// Restores jobs saved before the last quit. Jobs that weren't paused resume.
    func restore() {
        let records = (try? library.context.fetch(FetchDescriptor<DownloadRecord>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        for record in records {
            guard let request = record.request else {
                library.context.delete(record)
                continue
            }
            guard !jobs.contains(where: { $0.id == request.id }) else { continue }
            let job = Job(request: request)
            job.completedBytes = Int64(bytesOnDisk(request))
            if let message = record.errorMessage { job.state = .failed(message) }
            else { job.state = record.isPaused ? .paused : .queued }
            jobs.append(job)
        }
        try? library.context.save()
        schedule()
    }

    // MARK: Scheduling

    private func schedule() {
        var running = jobs.filter { $0.state == .running }.count
        for job in jobs where job.state == .queued && job.task == nil {
            guard running < maxConcurrentJobs else { break }
            start(job)
            if job.state == .running { running += 1 }
        }
        updateSamplerAndSleep()
    }

    private func start(_ job: Job) {
        guard let source = sources(job.request.descriptor.source) else {
            job.state = .failed("This model\u{2019}s source isn\u{2019}t available.")
            return
        }
        job.state = .running
        job.counter.set(Int64(bytesOnDisk(job.request)))
        job.completedBytes = job.counter.current
        job.lastSample = nil

        let request = job.request
        let headers = source.requestHeaders()
        let counter = job.counter
        let configuration = sessionConfiguration
        let reuseCache = settings.reuseHuggingFaceCache && request.descriptor.source == .huggingFace
        let cache = self.cache
        let perJobLimit = maxConcurrentFilesPerJob
        let urls = Dictionary(uniqueKeysWithValues: request.files.map { ($0.path, source.fileURL(for: request.descriptor, file: $0)) })

        job.task = Task { [weak self] in
            do {
                let reused = try await Self.downloadFiles(
                    request: request, urls: urls, headers: headers, counter: counter, configuration: configuration,
                    reuseCache: reuseCache, cache: cache, limit: perJobLimit
                )
                try Task.checkCancellation()
                await self?.finish(job, reusedBytes: reused)
            } catch is CancellationError {
                // Paused or cancelled; state already set by the caller.
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(job, message: DownloadManager.friendlyMessage(for: error, destination: request.destination))
            }
        }
    }

    /// The source's credentials when `url` is one of the source's own HTTPS hosts; none otherwise.
    nonisolated static func headers(_ headers: [String: String], for url: URL, source: ModelSourceKind) -> [String: String] {
        guard let scope = CredentialScope(source: source) else {
            return headers.filter { !CredentialScope.credentialHeaders.contains($0.key.lowercased()) }
        }
        return scope.headers(headers, for: url)
    }

    /// Runs off the main actor: links cached files, downloads the rest in parallel.
    nonisolated private static func downloadFiles(
        request: DownloadRequest, urls: [String: URL], headers: [String: String], counter: ByteCounter,
        configuration: URLSessionConfiguration, reuseCache: Bool, cache: HuggingFaceCache, limit: Int
    ) async throws -> Int64 {
        let limiter = AsyncLimiter(limit: limit)
        let reusedCounter = ByteCounter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for file in request.files {
                group.addTask {
                    try await limiter.run {
                        let destination = request.destination.appendingPathComponent(file.path)
                        // Second line of defence after DownloadPlanner: never write outside the model folder.
                        guard file.hasSafePath,
                              destination.standardizedFileURL.path.hasPrefix(request.destination.standardizedFileURL.path + "/") else {
                            throw ModelSourceError.invalidResponse("unsafe file path \u{201C}\(file.path)\u{201D} in the model listing")
                        }
                        let fm = FileManager.default
                        if reuseCache, !fm.fileExists(atPath: destination.path),
                           let cached = cache.cachedFile(repoID: request.descriptor.sourceID,
                                                         revision: request.descriptor.revision, file: file) {
                            let before = FileTransfer.bytesOnDisk(for: destination)
                            try HuggingFaceCache.link(cached: cached, to: destination)
                            try? fm.removeItem(at: destination.appendingPathExtension("part"))
                            counter.add(Int64(file.sizeBytes) - Int64(before))
                            reusedCounter.add(Int64(file.sizeBytes))
                            return
                        }
                        // File URLs can come from the source's metadata (Civitai's download links):
                        // credentials only go to the source's own hosts.
                        let url = urls[file.path]!
                        let spec = FileTransfer.Spec(
                            url: url, headers: Self.headers(headers, for: url, source: request.descriptor.source), destination: destination,
                            expectedSize: file.sizeBytes > 0 ? file.sizeBytes : nil, sha256: file.sha256
                        )
                        var attempt = 0
                        while true {
                            attempt += 1
                            do {
                                try await FileTransfer(spec: spec, configuration: configuration) { counter.add($0) }.run()
                                return
                            } catch let error as FileTransfer.TransferError where attempt < maxAttemptsPerFile {
                                // Corrupted or truncated: the part was discarded; try again.
                                if case .http = error { throw error }
                                continue
                            } catch let error as URLError where attempt < maxAttemptsPerFile
                                        && [.networkConnectionLost, .timedOut].contains(error.code) {
                                try await Task.sleep(for: .seconds(2 * attempt))
                                continue
                            }
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        return reusedCounter.current
    }

    private func finish(_ job: Job, reusedBytes: Int64) async {
        let request = job.request
        // Remove files from the previous version that the update no longer includes.
        if let previous = request.replacesInstalledID.flatMap(library.model(id:))?.variant {
            let keep = Set(request.files.map(\.path))
            for file in previous.files where !keep.contains(file.path) {
                try? FileManager.default.removeItem(at: request.destination.appendingPathComponent(file.path))
            }
        }
        let folder = request.destination
        let size = await Task.detached { ModelLibrary.allocatedSize(of: folder) }.value
        do {
            try library.install(request, diskBytes: size)
            if let record = record(for: job) { library.context.delete(record) }
            try? library.context.save()
            job.completedBytes = job.totalBytes
            job.reusedBytes = reusedBytes
            job.state = .completed
            job.task = nil
        } catch {
            fail(job, message: "Downloaded, but couldn\u{2019}t add it to the library: \(error.localizedDescription)")
        }
        schedule()
    }

    /// Turns transfer errors into a sentence with a next step.
    nonisolated static func friendlyMessage(for error: Error, destination: URL) -> String {
        let nsError = error as NSError
        let outOfSpace = (error as? CocoaError)?.code == .fileWriteOutOfSpace
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
        if outOfSpace {
            return "The disk is full. Free some space (or choose another models folder in Settings), then click Resume; finished files are kept."
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
                return "The connection was lost. Click Resume to continue from where it stopped."
            default: break
            }
        }
        let volumeMissing = !FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path)
            && destination.path.hasPrefix("/Volumes/")
        if volumeMissing || (error as? CocoaError)?.code == .fileNoSuchFile && destination.path.hasPrefix("/Volumes/") {
            return "The models folder isn\u{2019}t available. Reconnect the drive it\u{2019}s on, then click Resume."
        }
        if (error as? CocoaError)?.code == .fileWriteNoPermission {
            return "ModelForge can\u{2019}t write to the models folder. Choose another folder in Settings \u{2192} Storage."
        }
        return error.localizedDescription
    }

    private func fail(_ job: Job, message: String) {
        job.state = .failed(message)
        job.task = nil
        record(for: job)?.errorMessage = message
        try? library.context.save()
        schedule()
    }

    // MARK: Progress sampling & sleep

    private func updateSamplerAndSleep() {
        let anyRunning = jobs.contains { $0.state == .running }
        if anyRunning, sampler == nil {
            sampler = Task { [weak self] in
                while !Task.isCancelled {
                    self?.sample()
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        } else if !anyRunning {
            sampler?.cancel()
            sampler = nil
        }
        // Keep the Mac awake (display may still sleep) while downloading.
        if anyRunning, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading models")
        } else if !anyRunning, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    private func sample() {
        let now = Date()
        for job in jobs where job.state == .running {
            let bytes = job.counter.current
            if let last = job.lastSample {
                let elapsed = now.timeIntervalSince(last.date)
                if elapsed > 0 {
                    let instant = max(0, Double(bytes - last.bytes) / elapsed)
                    // Exponential smoothing keeps the ETA from jumping around.
                    job.bytesPerSecond = job.bytesPerSecond == 0 ? instant : job.bytesPerSecond * 0.8 + instant * 0.2
                }
            }
            job.lastSample = (now, bytes)
            job.completedBytes = min(bytes, job.totalBytes)
        }
    }

    // MARK: Helpers

    private func bytesOnDisk(_ request: DownloadRequest) -> UInt64 {
        request.files.reduce(0) { $0 + min($1.sizeBytes, FileTransfer.bytesOnDisk(for: request.destination.appendingPathComponent($1.path))) }
    }

    private func record(for job: Job) -> DownloadRecord? {
        let id = job.id
        return try? library.context.fetch(FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })).first
    }

    private func isFailed(_ job: Job) -> Bool {
        if case .failed = job.state { return true }
        return false
    }
}

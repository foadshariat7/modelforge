import Foundation
import Observation
import Security
import SwiftData

/// The Cloud module (Optional Module B): providers, prices, estimates, the spend
/// ledger and limits, and rented-GPU instances.
///
/// Instance safety, so nobody is billed for a forgotten machine:
/// - Instances start only for a confirmed job and are shut down after
///   `cloudIdleMinutes` with nothing to do (the app's timer), and independently by
///   the worker itself a few minutes later (`MF_IDLE_MINUTES`, in case the app is gone).
/// - A start that fails at any point terminates the pod it created.
/// - At launch, pods named `modelforge-…` that this run of the app didn't start are
///   offered for termination (`orphans()`); quitting asks before leaving one running.
@MainActor
@Observable
final class CloudService {
    struct ActiveInstance {
        var record: CloudInstance
        var client: RemoteWorkerClient
        var gpu: CloudGPU
        var workspace: String
        var busy = 0
    }

    private(set) var jobs: [CloudJob] = []
    private(set) var instances: [CloudInstance] = []
    private(set) var active: ActiveInstance?
    /// Shown while an instance starts ("Waiting for a GPU…").
    private(set) var instanceStatus: String?
    private(set) var gpuCatalog: [CloudGPU] = RunPodAPI.knownGPUs
    private(set) var gpuPricesAreLive = false

    /// Where a termination stands, per instance id. Missing: no termination in progress
    /// or pending. An instance is only marked stopped once RunPod accepted the termination.
    enum TerminationState: Equatable {
        case terminating
        case failed(String)
    }
    private(set) var termination: [String: TerminationState] = [:]

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let credentials: CredentialStore
    @ObservationIgnored let http: HTTPClient
    @ObservationIgnored private var priceCache: [String: (price: HostedPrice, date: Date)] = [:]
    @ObservationIgnored private var idleTimer: Task<Void, Never>?
    @ObservationIgnored private var starting: Task<ActiveInstance, Error>?
    /// The worker image: Settings override, else `MFWorkerImage` from Info.plist.
    @ObservationIgnored var bundleWorkerImage: String = (Bundle.main.object(forInfoDictionaryKey: "MFWorkerImage") as? String) ?? ""
    /// Tests point instances at a local server instead of RunPod's proxy.
    @ObservationIgnored var instanceURL: (String) -> URL = { RunPodAPI.proxyURL(podID: $0) }
    @ObservationIgnored var startupTimeout: TimeInterval = 20 * 60
    /// The per-instance secret (tests use a fixed one for a local server).
    @ObservationIgnored var makeToken: () -> String = { CloudService.randomToken() }
    /// Seconds between pod status checks while starting.
    @ObservationIgnored var startupPollInterval: Duration = .seconds(5)

    init(context: ModelContext, settings: AppSettings, credentials: CredentialStore, http: HTTPClient = URLSessionHTTPClient()) {
        self.context = context
        self.settings = settings
        self.credentials = credentials
        self.http = http
        reload()
        // Records from a previous run that never stopped: the app can't reach them any
        // more (the token isn't kept), so `orphans()` offers to terminate them.
    }

    func reload() {
        jobs = (try? context.fetch(FetchDescriptor<CloudJob>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
        instances = (try? context.fetch(FetchDescriptor<CloudInstance>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))) ?? []
    }

    func save() {
        try? context.save()
        reload()
    }

    // MARK: Keys and providers

    func hasKey(_ provider: CloudProviderKind) -> Bool { credentials.value(for: provider.credential) != nil }

    func setKey(_ key: String?, for provider: CloudProviderKind) throws {
        try credentials.set(key, for: provider.credential)
        if provider == .fal { priceCache = [:] }
    }

    func hosted(_ provider: CloudProviderKind) throws -> HostedProvider {
        guard let key = credentials.value(for: provider.credential) else { throw CloudError.noKey(provider) }
        switch provider {
        case .fal: return FalProvider(http: http, key: key)
        case .replicate: return ReplicateProvider(http: http, key: key)
        case .runpod: throw CloudError.rejected("RunPod isn\u{2019}t a hosted-model provider.")
        }
    }

    func runPod() throws -> RunPodAPI {
        guard let key = credentials.value(for: .runpod) else { throw CloudError.noKey(.runpod) }
        return RunPodAPI(http: http, key: key)
    }

    func validate(_ provider: CloudProviderKind, key: String) async throws -> String {
        switch provider {
        case .fal: return try await FalProvider(http: http, key: key).validate(key: key)
        case .replicate: return try await ReplicateProvider(http: http, key: key).validate(key: key)
        case .runpod: return try await RunPodAPI(http: http, key: key).validate()
        }
    }

    var workerImage: String {
        let override = settings.cloudWorkerImage.trimmingCharacters(in: .whitespaces)
        return override.isEmpty ? bundleWorkerImage : override
    }

    // MARK: Spending

    var spentThisMonth: Double { CloudSpend.thisMonth(jobs: jobs, instances: instances) }
    var jobLimitUSD: Double { settings.cloudJobLimitUSD }
    var idleMinutes: Int { settings.cloudIdleMinutes }
    var monthlyLimitUSD: Double { settings.cloudMonthlyLimitUSD }

    /// Confirmed jobs that haven't finished yet hold their estimate here (keyed by the
    /// queue's job id), so two queued jobs can't both fit into the same remaining
    /// monthly allowance. Released when the job ends (or, for hosted jobs, once their
    /// `CloudJob` record counts the estimate in `spentThisMonth`).
    private(set) var reservations: [UUID: Double] = [:]
    /// Confirmation order, so a starting job only competes with jobs confirmed before it.
    @ObservationIgnored private var reservationOrder: [UUID: Int] = [:]
    @ObservationIgnored private var nextReservation = 0
    var reservedUSD: Double { reservations.values.reduce(0, +) }

    func reserve(_ id: UUID, estimate: CloudCostEstimate) {
        reservations[id] = estimate.usd + estimate.idleUSD
        reservationOrder[id] = nextReservation
        nextReservation += 1
    }

    func releaseReservation(_ id: UUID) {
        reservations[id] = nil
        reservationOrder[id] = nil
    }

    /// The limits, counting what's spent this month plus reservations. A new job (no
    /// reservation yet) counts every reservation; a job about to start (`excluding` its
    /// own reservation) counts only those confirmed before it, so jobs queued behind it
    /// can't block it, and it can't take the allowance of jobs ahead of it.
    func limitCheck(_ estimate: CloudCostEstimate, excluding reservation: UUID? = nil) -> SpendLimits.Decision {
        let cutoff = reservation.flatMap { reservationOrder[$0] } ?? Int.max
        let reserved = reservations.filter { $0.key != reservation && (reservationOrder[$0.key] ?? 0) < cutoff }.values.reduce(0, +)
        return SpendLimits.check(estimate: estimate.usd + estimate.idleUSD, jobLimit: settings.cloudJobLimitUSD,
                                 monthlyLimit: settings.cloudMonthlyLimitUSD, spentThisMonth: spentThisMonth + reserved)
    }

    // MARK: Estimates: hosted

    /// Price and cost of running `request` on a hosted model. Throws when no price is known:
    /// ModelForge never starts a paid job without showing what it costs.
    func estimate(hosted model: HostedModel, request: HostedRequest) async throws -> CloudCostEstimate {
        let (price, live) = try await price(of: model)
        let calls = Int((Double(max(1, request.count)) / Double(max(1, model.maxPerCall))).rounded(.up))
        let cost = price.cost(for: request)
        var breakdown = [cost.line]
        if !live, let asOf = price.asOf { breakdown.append("\(model.provider.title)\u{2019}s listed price (\(asOf)); check their site for changes") }
        let seconds: Double = model.media == .video ? 90 : model.media == .audio ? 30 : 10
        return CloudCostEstimate(provider: model.provider, model: model.id, gpu: nil, seconds: seconds * Double(calls),
                                 usd: cost.usd, breakdown: breakdown, livePrice: live)
    }

    private func price(of model: HostedModel) async throws -> (HostedPrice, live: Bool) {
        if let cached = priceCache[model.id], Date().timeIntervalSince(cached.date) < 3600 { return (cached.price, true) }
        if let provider = try? hosted(model.provider), let live = try? await provider.prices(for: [model])[model.id] {
            priceCache[model.id] = (live, .now)
            return (live, true)
        }
        if let table = model.tablePrice { return (table, false) }
        if !hasKey(model.provider) { throw CloudError.noKey(model.provider) }
        throw CloudError.unavailable("\(model.provider.title) didn\u{2019}t return a price for \(model.title), so ModelForge won\u{2019}t start it. Try again in a moment.")
    }

    // MARK: Estimates: rented GPUs

    /// Refreshes GPU prices from RunPod (falls back to the bundled table).
    func refreshGPUPrices() async {
        guard let api = try? runPod() else { return }
        var updated: [CloudGPU] = []
        var live = true
        for gpu in RunPodAPI.knownGPUs {
            if let fresh = try? await api.gpuType(gpu) { updated.append(fresh) } else { updated.append(gpu); live = false }
        }
        gpuCatalog = updated
        gpuPricesAreLive = live
    }

    /// GPUs with enough memory for a job needing `bytes`, cheapest first.
    func gpus(for bytes: UInt64) -> [CloudGPU] {
        let neededGB = Double(bytes) / 1_073_741_824 * 1.1 // CUDA needs about what the Mac estimate says, plus headroom
        return gpuCatalog
            .filter { Double($0.memoryGB) >= neededGB && $0.pricePerHour(secure: settings.cloudSecure) != nil }
            .sorted { $0.pricePerHour(secure: settings.cloudSecure)! < $1.pricePerHour(secure: settings.cloudSecure)! }
    }

    /// Cost of a job on a rented GPU: start-up (if no instance is running), model download,
    /// the work itself, and the idle time before automatic shutdown.
    func estimate(rented gpu: CloudGPU, modelName: String, weightsBytes: UInt64, workSecondsOnRTX4090: Double) -> CloudCostEstimate {
        let perHour = gpu.pricePerHour(secure: settings.cloudSecure) ?? 0
        let reuse = active.map { $0.gpu.id == gpu.id } ?? false
        let startup: Double = reuse ? 0 : 240           // image pull and boot
        let download = reuse ? 0 : Double(weightsBytes) / 150_000_000 + 20 // ~150 MB/s from Hugging Face
        let work = workSecondsOnRTX4090 / max(0.3, gpu.speed) + 15
        let seconds = startup + download + work
        let idle = Double(settings.cloudIdleMinutes) * 60
        var breakdown: [String] = []
        if !reuse { breakdown.append("Starting the GPU and downloading the model: ~\(Int((startup + download) / 60) + 1) min") }
        breakdown.append("Running: ~\(max(1, Int(work / 60))) min")
        breakdown.append("\(gpu.name) at \(SpendLimits.usd(perHour))/h\(gpuPricesAreLive ? "" : " (listed price; live once your key is set)")")
        return CloudCostEstimate(provider: .runpod, model: modelName, gpu: gpu, seconds: seconds, usd: seconds / 3600 * perHour,
                                 breakdown: breakdown, livePrice: gpuPricesAreLive, idleUSD: idle / 3600 * perHour)
    }

    // MARK: Jobs

    @discardableResult
    func record(_ job: CloudJob) -> CloudJob {
        context.insert(job)
        save()
        return job
    }

    // MARK: Instances

    /// A ready instance with `gpu` (reused when one is already running), started if needed.
    func ensureInstance(gpu: CloudGPU, onStatus: @escaping @MainActor (String) -> Void) async throws -> ActiveInstance {
        idleTimer?.cancel()
        if var current = active, current.gpu.id == gpu.id, current.record.isRunning {
            current.busy += 1
            active = current
            return current
        }
        if let active { await terminate(active.record) } // a different GPU is needed
        if let starting {
            _ = try await starting.value
            if var current = active { current.busy += 1; active = current; return current }
        }
        let task = Task { @MainActor in try await self.startInstance(gpu: gpu, onStatus: onStatus) }
        starting = task
        defer { starting = nil }
        var ready = try await task.value
        ready.busy = 1
        active = ready
        return ready
    }

    private func startInstance(gpu: CloudGPU, onStatus: @escaping @MainActor (String) -> Void) async throws -> ActiveInstance {
        let api = try runPod()
        guard !workerImage.isEmpty else {
            throw CloudError.unavailable("No remote worker image is configured. Set one in Settings \u{2192} Cloud (see Docker/README.md).")
        }
        let token = makeToken()
        var env = ["MF_TOKEN": token, "MF_IDLE_MINUTES": String(settings.cloudIdleMinutes + 5)]
        if settings.cloudSendHuggingFaceToken, let hf = credentials.huggingFaceToken { env["HF_TOKEN"] = hf }
        let name = RunPodAPI.namePrefix + UUID().uuidString.prefix(8).lowercased()

        onStatus("Requesting a \(gpu.name) from RunPod\u{2026}")
        instanceStatus = "Requesting a \(gpu.name)\u{2026}"
        defer { instanceStatus = nil }
        let pod = try await api.createPod(name: name, image: workerImage, gpuID: gpu.id, env: env, secure: settings.cloudSecure)
        let record = CloudInstance(id: pod.id, provider: .runpod, gpuName: gpu.name,
                                   costPerHour: pod.costPerHour > 0 ? pod.costPerHour : (gpu.pricePerHour(secure: settings.cloudSecure) ?? 0))
        context.insert(record)
        save()
        do {
            let deadline = Date().addingTimeInterval(startupTimeout)
            var status = pod.status
            while status != "RUNNING" {
                guard Date() < deadline else { throw CloudError.unavailable("The GPU didn\u{2019}t start within \(Int(startupTimeout / 60)) minutes.") }
                if ["EXITED", "ERROR", "TERMINATED"].contains(status) { throw CloudError.unavailable("RunPod reported the instance as \(status.lowercased()).") }
                try await Task.sleep(for: startupPollInterval)
                guard let current = try await api.pod(id: pod.id) else { throw CloudError.unavailable("The instance disappeared while starting.") }
                status = current.status
                onStatus(status == "PROVISIONING" ? "Waiting for a \(gpu.name)\u{2026}" : "Starting ModelForge\u{2019}s engine on the \(gpu.name)\u{2026}")
                instanceStatus = onStatusText(status, gpu: gpu)
            }
            let client = try RemoteWorkerClient(baseURL: instanceURL(pod.id), token: token)
            var health: JSONValue?
            while health == nil {
                guard Date() < deadline else { throw CloudError.unavailable("The engine on the instance didn\u{2019}t answer.") }
                health = try? await client.health()
                if health == nil { try await Task.sleep(for: startupPollInterval) }
            }
            onStatus("Connected to the \(gpu.name).")
            return ActiveInstance(record: record, client: client, gpu: gpu, workspace: health?["workspace"]?.string ?? "/workspace")
        } catch {
            // Never leave a half-started instance billing. Only mark it stopped once RunPod
            // accepted the termination; otherwise it stays listed as running (and billing),
            // so the GPUs screen, the quit check and the next orphan scan still see it.
            do {
                try await api.terminate(id: pod.id)
                record.stoppedAt = .now
                record.lastError = error.localizedDescription
            } catch let cleanupError {
                record.lastError = Self.cleanupFailedMessage(startError: error, cleanupError: cleanupError)
            }
            save()
            throw error
        }
    }

    private func onStatusText(_ status: String, gpu: CloudGPU) -> String {
        status == "PROVISIONING" ? "Waiting for a \(gpu.name)\u{2026}" : "Starting the engine on the \(gpu.name)\u{2026}"
    }

    /// Called when a job on the active instance ends; shuts it down after the idle period.
    func jobFinished() {
        guard var current = active else { return }
        current.busy = max(0, current.busy - 1)
        active = current
        guard current.busy == 0 else { return }
        idleTimer?.cancel()
        let minutes = settings.cloudIdleMinutes
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self, let active = self.active, active.busy == 0 else { return }
            await self.terminate(active.record)
        }
    }

    /// Shown on an instance whose startup failed and whose shutdown RunPod didn't confirm.
    nonisolated static func cleanupFailedMessage(startError: Error, cleanupError: Error) -> String {
        "Startup failed (\(startError.localizedDescription)) and shutting the GPU down failed too "
            + "(\(cleanupError.localizedDescription)). It may still be billing: press Terminate, or stop it in RunPod\u{2019}s console."
    }

    /// Asks RunPod to terminate `instance`. Returns true only when RunPod accepted it;
    /// otherwise the instance stays listed as running (and possibly billing) with
    /// `termination[id] == .failed`.
    @discardableResult
    func terminate(_ instance: CloudInstance) async -> Bool {
        if active?.record.id == instance.id { active = nil; idleTimer?.cancel() }
        termination[instance.id] = .terminating
        do {
            try await runPod().terminate(id: instance.id)
            instance.stoppedAt = .now
            instance.lastError = nil
            termination[instance.id] = nil
            save()
            return true
        } catch {
            let message = "Couldn\u{2019}t terminate: \(error.localizedDescription). It may still be billing: try again, or stop it in RunPod\u{2019}s console."
            instance.lastError = message
            termination[instance.id] = .failed(message)
            save()
            return false
        }
    }

    /// Terminates every running instance; returns the ones RunPod didn't confirm (empty when all stopped).
    @discardableResult
    func terminateAll() async -> [CloudInstance] {
        var failed: [CloudInstance] = []
        for instance in instances where instance.isRunning {
            if await !terminate(instance) { failed.append(instance) }
        }
        return failed
    }

    var runningInstances: [CloudInstance] { instances.filter(\.isRunning) }

    /// Pods named `modelforge-…` still billing that this run of the app isn't using.
    func orphans() async throws -> [RunPodAPI.Pod] {
        let pods = try await runPod().listPods()
        let live = Set(pods.map(\.id))
        for instance in instances where instance.isRunning && !live.contains(instance.id) {
            instance.stoppedAt = .now // gone on RunPod's side
        }
        save()
        // Pods with a running record are already listed (with a Terminate button); don't show them twice.
        let tracked = Set(instances.filter(\.isRunning).map(\.id))
        return pods.filter { $0.isModelForge && $0.isBilling && $0.id != active?.record.id && !tracked.contains($0.id) }
    }

    func terminate(pod: RunPodAPI.Pod) async throws {
        try await runPod().terminate(id: pod.id)
        if let record = instances.first(where: { $0.id == pod.id }) {
            record.stoppedAt = .now
        } else {
            // Not in this Mac's records (started elsewhere or records lost): log the termination.
            let record = CloudInstance(id: pod.id, provider: .runpod, gpuName: pod.gpuID ?? "GPU", costPerHour: pod.costPerHour,
                                       startedAt: pod.createdAt ?? .now)
            record.stoppedAt = .now
            context.insert(record)
        }
        save()
    }

    /// Uploads a single-file family's configs (fetched once, ~3 MB) to the instance; returns the folder there.
    func uploadConfigs(_ family: SingleFileConfigs.Family, from configs: SingleFileConfigs, to instance: ActiveInstance) async throws -> String {
        let folder = try await configs.ensure(family)
        let prefix = "configs/\(DownloadPlanner.sanitize(family.repoID))"
        var root: String?
        for file in family.files {
            let remote = try await instance.client.upload(folder.appendingPathComponent(file), as: "\(prefix)/\(file)")
            root = root ?? String(remote.dropLast(file.count + 1))
        }
        return root ?? "\(instance.workspace)/inputs/\(prefix)"
    }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

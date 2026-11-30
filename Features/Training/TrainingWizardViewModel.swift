import Foundation
import Observation

/// State for the New Training wizard: goal → base model → pictures → settings → review.
@MainActor
@Observable
final class TrainingWizardViewModel {
    enum Step: Int, CaseIterable {
        case goal, base, pictures, settings, review

        var title: String {
            switch self {
            case .goal: return "Goal"
            case .base: return "Base model"
            case .pictures: return "Pictures"
            case .settings: return "Settings"
            case .review: return "Review"
            }
        }
    }

    /// An installed model as a training base: trainable, or why not.
    struct BaseOption: Identifiable {
        var model: RunnableModel
        var estimate: TrainingEstimate?
        var problem: String?
        var note: String?
        var id: String { model.id }
    }

    var step: Step = .goal
    var goal: TrainingGoal = .style {
        didSet { if goal != oldValue { config.goal = goal; config.flip = goal.flipsImages; config.samplePrompts = Array(goal.samplePromptExamples.prefix(2)) } }
    }
    var baseModelID: String? {
        didSet { if baseModelID != oldValue { baseChanged() } }
    }
    var candidates: [TrainingDataset.Candidate] = []
    var unreadable = 0
    var duplicates = 0
    var config: TrainingConfig
    var rightsConfirmed = false
    var consentConfirmed = false
    var isWorking = false
    var errorMessage: String?
    /// Captioning: which pictures (all, or only those without a caption).
    var captionOnlyEmpty = true
    /// Cloud module: train on a rented GPU instead of this Mac.
    var trainOnCloud = false
    var cloudGPUID: String?
    var cloudConfirmation: CloudRunModel.Confirmation?

    @ObservationIgnored private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
        config = TrainingConfig.defaults(goal: .style, architecture: .sdxl, imageCount: 20)
        baseModelID = baseOptions.first { $0.problem == nil }?.id
        baseChanged()
    }

    var service: TrainingService { appState.training }
    var budget: MemoryBudget { appState.memoryBudget }

    // MARK: Base models

    var baseOptions: [BaseOption] {
        let models = appState.library.models.compactMap(RunnableModel.init).filter { $0.mediaKind == .image && $0.isSelectableBaseModel }
        return models.map { model in
            var model = model
            model.architecture = TrainingService.effectiveArchitecture(of: model)
            var option = BaseOption(model: model)
            if !TrainingService.supportedArchitectures.contains(model.architecture) {
                option.problem = model.architecture == .unknown
                    ? "Unknown model family."
                    : "\(model.architecture.title) models can\u{2019}t be trained yet (SD 1.5, SDXL and FLUX.1 can)."
            } else if case .unsupported(let reason) = appState.imageBackend.support(for: model) {
                option.problem = reason
            } else {
                let settings = TrainingConfig.defaults(goal: goal, architecture: model.architecture, imageCount: max(10, usableCount)).memory
                option.estimate = MemoryEstimator.estimateTraining(variant: model.variant, architecture: model.architecture, settings: settings)
                if model.isDistilled {
                    option.note = "Few-step (distilled) model: a LoRA can make it lose some speed or quality. A regular version trains better."
                }
            }
            return option
        }
        .sorted { ($0.problem == nil ? 0 : 1, $0.model.name) < ($1.problem == nil ? 0 : 1, $1.model.name) }
    }

    var base: RunnableModel? {
        guard let baseModelID, let installed = appState.library.model(id: baseModelID), var model = RunnableModel(installed) else { return nil }
        model.architecture = TrainingService.effectiveArchitecture(of: model)
        return model
    }

    private func baseChanged() {
        guard let base else { return }
        let resolution = TrainingConfig.nativeResolution(base.architecture)
        config.memory.resolution = resolution
        config.apply(config.preset == .custom ? .balanced : config.preset, imageCount: max(1, usableCount))
    }

    // MARK: Pictures

    var usable: [TrainingDataset.Candidate] { candidates.filter { $0.shortSide >= TrainingDataset.minimumShortSide } }
    var usableCount: Int { usable.count }

    var issues: [TrainingDataset.Issue] {
        TrainingDataset.issues(candidates: candidates, unreadable: unreadable, duplicates: duplicates,
                               resolution: config.memory.resolution, goal: goal)
    }

    func add(_ urls: [URL]) async {
        isWorking = true
        defer { isWorking = false }
        let scan = await Task.detached(priority: .userInitiated) { TrainingDataset.scan(urls) }.value
        let known = Set(candidates.map(\.url))
        candidates += scan.candidates.filter { !known.contains($0.url) }
        unreadable += scan.unreadable.count
        duplicates += scan.duplicates
        if config.preset != .custom { config.apply(config.preset, imageCount: usableCount) }
        if config.name.isEmpty, let folder = urls.first, urls.count == 1, folder.hasDirectoryPath {
            config.name = folder.lastPathComponent
        }
    }

    func remove(_ candidate: TrainingDataset.Candidate) {
        candidates.removeAll { $0.url == candidate.url }
        if config.preset != .custom { config.apply(config.preset, imageCount: usableCount) }
    }

    func removeAll() {
        candidates = []
        unreadable = 0
        duplicates = 0
    }

    func setCaption(_ caption: String, for url: URL) {
        guard let index = candidates.firstIndex(where: { $0.url == url }) else { return }
        candidates[index].caption = caption
    }

    var captionTargets: [TrainingDataset.Candidate] {
        captionOnlyEmpty ? usable.filter { $0.caption.trimmingCharacters(in: .whitespaces).isEmpty } : usable
    }

    func autoCaption() async {
        let targets = captionTargets
        guard !targets.isEmpty else { return }
        errorMessage = nil
        do {
            let captions = try await service.caption(targets.map(\.url))
            for (candidate, caption) in zip(targets, captions) where !caption.isEmpty {
                setCaption(caption, for: candidate.url)
            }
        } catch let error as WorkerError where error.code == "cancelled" {
            return
        } catch {
            errorMessage = "Captioning failed: \(error.localizedDescription)"
        }
    }

    // MARK: Settings

    var estimate: TrainingEstimate? {
        guard let base else { return nil }
        var settings = config.memory
        settings.makesSamples = config.sampleEvery > 0 && config.samplePrompts.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return MemoryEstimator.estimateTraining(variant: base.variant, architecture: base.architecture, settings: settings)
    }

    var tier: CompatibilityTier? { estimate.map { budget.tier(forRequiredBytes: $0.totalBytes) } }

    /// Rough total time, from measured step times scaled by GPU cores.
    var estimatedSeconds: Double? {
        guard let base else { return nil }
        let perStep = MemoryEstimator.trainingSecondsPerStep(architecture: base.architecture, settings: config.memory,
                                                             gpuCores: appState.hardware.gpuCoreCount)
        let samples = config.sampleEvery > 0 ? Double(config.steps / config.sampleEvery + 1) * Double(config.samplePrompts.count) * 6 : 0
        return perStep * Double(config.steps) + 60 + samples
    }

    var resolutionChoices: [Int] {
        switch base?.architecture {
        case .sd15?: return [512, 640, 768]
        default: return [512, 768, 1024]
        }
    }

    func applyPreset(_ preset: TrainingPreset) {
        config.apply(preset, imageCount: usableCount)
    }

    /// Any manual change makes the settings "Custom".
    func markCustom() {
        config.preset = .custom
    }

    // MARK: Cloud

    var cloudEnabled: Bool { appState.settings.cloudEnabled }

    var cloudGPUs: [CloudGPU] { Array(appState.cloud.gpus(for: estimate?.totalBytes ?? 0).prefix(3)) }

    var cloudGPU: CloudGPU? { cloudGPUs.first { $0.id == cloudGPUID } ?? cloudGPUs.first }

    /// Why training can't run in the cloud right now.
    var cloudProblem: String? {
        if !appState.cloud.hasKey(.runpod) { return "Add your RunPod key in Settings \u{2192} Cloud." }
        if appState.cloud.workerImage.isEmpty { return "Set the remote worker image in Settings \u{2192} Cloud." }
        guard let id = baseModelID, appState.library.model(id: id)?.descriptor?.source == .huggingFace else {
            return "Cloud training needs a base model downloaded from Hugging Face."
        }
        if cloudGPU == nil { return "No rented GPU has enough memory for these settings." }
        return nil
    }

    var cloudEstimate: CloudCostEstimate? {
        guard let base, let gpu = cloudGPU else { return nil }
        // Measured Mac step times, scaled to an RTX 4090 (about 2.5× an M5 Max for this work).
        let perStep = MemoryEstimator.trainingSecondsPerStep(architecture: base.architecture, settings: config.memory, gpuCores: 40) / 2.5
        let samples = config.sampleEvery > 0 ? Double(config.steps / config.sampleEvery + 1) * Double(config.samplePrompts.count) * 3 : 0
        let weights = base.variant.components.reduce(UInt64(0)) { $0 + $1.storedBytes }
        var estimate = appState.cloud.estimate(rented: gpu, modelName: base.name, weightsBytes: max(weights, base.variant.diskBytes),
                                               workSecondsOnRTX4090: perStep * Double(config.steps) + samples + 60)
        estimate.breakdown.insert("Uploading \(usableCount) pictures, then \(config.steps) steps", at: 0)
        return estimate
    }

    func requestCloudConfirmation() {
        guard let estimate = cloudEstimate, let gpu = cloudGPU, cloudProblem == nil else { return }
        let cloud = appState.cloud
        let uploads = ["\(usableCount) training pictures and their captions", "Your training settings and sample prompts",
                       "The instance downloads \(base?.name ?? "the base model") itself from Hugging Face"]
        cloudConfirmation = CloudRunModel.Confirmation(
            options: CloudRunOptions(provider: .runpod, hostedModelID: nil, gpu: gpu, estimate: estimate, uploadSummary: uploads.joined(separator: "; ")),
            choice: CloudRunModel.Choice(id: "gpu:\(gpu.id)", title: gpu.name, detail: "", provider: .runpod, gpu: gpu),
            uploads: uploads, decision: cloud.limitCheck(estimate), spentThisMonth: cloud.spentThisMonth,
            monthlyLimit: appState.settings.cloudMonthlyLimitUSD, idleMinutes: appState.settings.cloudIdleMinutes)
    }

    // MARK: Navigation

    var problemForCurrentStep: String? {
        switch step {
        case .goal:
            return goal.isExperimental ? "Music LoRA training isn\u{2019}t available yet." : nil
        case .base:
            guard let option = baseOptions.first(where: { $0.id == baseModelID }) else { return "Choose a base model." }
            return option.problem
        case .pictures:
            if let blocking = issues.first(where: { $0.severity == .blocking }) { return blocking.message }
            if config.trigger.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose a trigger word." }
            if config.trigger.contains(where: { $0.isNewline }) { return "The trigger word can\u{2019}t contain line breaks." }
            if !rightsConfirmed { return "Confirm you have the rights to use these pictures." }
            if goal == .subject, !consentConfirmed { return "Confirm that anyone shown agreed to this." }
            return nil
        case .settings:
            if config.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Name your LoRA." }
            if config.steps < 10 { return "Use at least 10 steps." }
            return nil
        case .review:
            return nil
        }
    }

    func next() {
        guard problemForCurrentStep == nil, let next = Step(rawValue: step.rawValue + 1) else { return }
        if step == .pictures, config.name.isEmpty { config.name = config.trigger }
        step = next
    }

    func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }

    /// Prepares the pictures into a new run and starts training. Returns the run.
    func createAndStart() async -> TrainingRun? {
        guard let base, let estimate else { return nil }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        var config = self.config
        if trainOnCloud {
            config.cloudGPU = cloudGPU
            config.cloudEstimateUSD = cloudEstimate?.usd
        }
        config.trigger = config.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        config.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let run = try await service.createRun(config: config, base: base, candidates: usable, estimatedBytes: estimate.totalBytes)
            service.launch(run) // progress and errors show on the run
            return run
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

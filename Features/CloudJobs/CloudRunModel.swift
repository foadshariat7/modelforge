import Foundation
import Observation

/// What a workspace hands the Cloud UI to work out choices and an estimate.
struct CloudRunInputs: Hashable {
    var modelID: String
    var media: MediaKind
    var prompt: String
    var width: Int
    var height: Int
    var count: Int
    var steps: Int
    var frames: Int
    var durationSeconds: Double
    var hasStartImage: Bool
    var loraCount: Int
    /// The local memory estimate (sizes the rented GPU).
    var estimateBytes: UInt64
}

/// "Run on: This Mac / Cloud" for a workspace: the cloud choices for the selected model
/// (hosted models that match it, and rented GPUs big enough for it), a live estimate,
/// and the confirmation every cloud job needs before it starts.
@MainActor
@Observable
final class CloudRunModel {
    struct Choice: Identifiable, Hashable {
        var id: String
        var title: String
        var detail: String
        var provider: CloudProviderKind
        var hostedModelID: String?
        var gpu: CloudGPU?
        /// Why it can't be used right now (no key, not a Hugging Face model…).
        var unavailable: String?
    }

    struct Confirmation: Identifiable {
        let id = UUID()
        var options: CloudRunOptions
        var choice: Choice
        var uploads: [String]
        var decision: SpendLimits.Decision
        var spentThisMonth: Double
        var monthlyLimit: Double
        var idleMinutes: Int
    }

    var target: RunTarget = .local
    var choiceID: String?
    private(set) var choices: [Choice] = []
    private(set) var estimate: CloudCostEstimate?
    private(set) var estimateError: String?
    private(set) var isEstimating = false
    var confirmation: Confirmation?

    @ObservationIgnored private let appState: AppState
    @ObservationIgnored private var inputs: CloudRunInputs?

    init(appState: AppState) {
        self.appState = appState
    }

    var cloud: CloudService { appState.cloud }
    var selectedChoice: Choice? { choices.first { $0.id == choiceID } }

    /// Rebuilds the choices and estimate for new inputs (called from the view's `.task(id:)`).
    func refresh(_ inputs: CloudRunInputs, hosted: HostedRequest) async {
        self.inputs = inputs
        guard let installed = appState.library.model(id: inputs.modelID), let model = RunnableModel(installed) else {
            choices = []
            estimate = nil
            return
        }
        choices = buildChoices(model: model, installed: installed, inputs: inputs)
        if selectedChoice == nil || selectedChoice?.unavailable != nil {
            choiceID = choices.first { $0.unavailable == nil }?.id ?? choices.first?.id
        }
        guard target == .cloud else { return }
        await updateEstimate(model: model, installed: installed, hosted: hosted)
    }

    private func buildChoices(model: RunnableModel, installed: InstalledModel, inputs: CloudRunInputs) -> [Choice] {
        var result: [Choice] = []
        for hosted in HostedCatalog.options(for: model, media: inputs.media, hasStartImage: inputs.hasStartImage) {
            var choice = Choice(id: "hosted:\(hosted.provider.rawValue):\(hosted.id)", title: "\(hosted.title) on \(hosted.provider.title)",
                                detail: "Hosted \u{00B7} pay per \(inputs.media == .image ? "picture" : inputs.media == .video ? "clip" : "clip")",
                                provider: hosted.provider, hostedModelID: hosted.id)
            if !cloud.hasKey(hosted.provider) { choice.unavailable = "Add your \(hosted.provider.title) key in Settings \u{2192} Cloud." }
            if inputs.loraCount > 0 { choice.unavailable = "Hosted models can\u{2019}t use your LoRAs. Use a rented GPU, or remove the LoRAs." }
            result.append(choice)
        }
        let isHuggingFace = installed.descriptor?.source == .huggingFace
        for gpu in cloud.gpus(for: inputs.estimateBytes).prefix(3) {
            var choice = Choice(id: "gpu:\(gpu.id)", title: "\(gpu.name) (\(gpu.memoryGB) GB) on RunPod",
                                detail: "Rented GPU \u{00B7} \(SpendLimits.usd(gpu.pricePerHour(secure: appState.settings.cloudSecure) ?? 0))/h \u{00B7} runs your exact model\(inputs.loraCount > 0 ? " and LoRAs" : "")",
                                provider: .runpod, gpu: gpu)
            if !cloud.hasKey(.runpod) { choice.unavailable = "Add your RunPod key in Settings \u{2192} Cloud." }
            else if !isHuggingFace { choice.unavailable = "Only models downloaded from Hugging Face can run on a rented GPU." }
            else if cloud.workerImage.isEmpty { choice.unavailable = "Set the remote worker image in Settings \u{2192} Cloud." }
            result.append(choice)
        }
        return result
    }

    func updateEstimate() async {
        guard let inputs, let installed = appState.library.model(id: inputs.modelID), let model = RunnableModel(installed) else { return }
        await updateEstimate(model: model, installed: installed, hosted: lastHosted ?? HostedRequest(image: .init(prompt: "", width: 1024, height: 1024, steps: 4)))
    }

    @ObservationIgnored private var lastHosted: HostedRequest?

    private func updateEstimate(model: RunnableModel, installed: InstalledModel, hosted: HostedRequest) async {
        lastHosted = hosted
        guard let choice = selectedChoice else { estimate = nil; return }
        estimateError = nil
        if let unavailable = choice.unavailable {
            estimate = nil
            estimateError = unavailable
            return
        }
        isEstimating = true
        defer { isEstimating = false }
        if let id = choice.hostedModelID, let hostedModel = HostedCatalog.models.first(where: { $0.id == id && $0.provider == choice.provider }) {
            do {
                estimate = try await cloud.estimate(hosted: hostedModel, request: hosted)
            } catch {
                estimate = nil
                estimateError = error.localizedDescription
            }
        } else if let gpu = choice.gpu, let inputs {
            let weights = model.variant.components.reduce(UInt64(0)) { $0 + $1.storedBytes }
            estimate = cloud.estimate(rented: gpu, modelName: model.name, weightsBytes: max(weights, model.variant.diskBytes),
                                      workSecondsOnRTX4090: Self.workSeconds(model.architecture, inputs: inputs))
        }
    }

    /// Rough generation time on an RTX 4090 (time estimates only).
    static func workSeconds(_ architecture: ModelArchitecture, inputs: CloudRunInputs) -> Double {
        let megapixels = Double(inputs.width * inputs.height) / 1_048_576
        let count = Double(max(1, inputs.count))
        switch inputs.media {
        case .image:
            let perStep: Double
            switch architecture {
            case .sd15, .sd2: perStep = 0.2 * megapixels
            case .sdxl: perStep = 0.12 * megapixels
            case .sd3: perStep = 0.25 * megapixels
            default: perStep = 0.45 * megapixels
            }
            return (Double(inputs.steps) * perStep + 3) * count + 20
        case .video:
            return Double(inputs.steps) * Double(max(1, inputs.frames)) * megapixels * 0.03 * count + 60
        case .audio:
            return (inputs.durationSeconds * 1.5 + Double(inputs.steps) * 0.1) * count + 30
        }
    }

    // MARK: Confirmation

    /// Prepares the confirmation sheet; returns false (with `estimateError`) if nothing can run.
    @discardableResult
    func requestConfirmation(uploads: [String]) -> Bool {
        guard let choice = selectedChoice, choice.unavailable == nil, let estimate else {
            if estimateError == nil { estimateError = "Choose a cloud option first." }
            return false
        }
        var list = uploads
        if choice.provider == .runpod {
            list.append("The instance downloads the model itself from Hugging Face\(appState.settings.cloudSendHuggingFaceToken ? " (with your Hugging Face token, for gated models)" : "").")
        }
        confirmation = Confirmation(
            options: CloudRunOptions(provider: choice.provider, hostedModelID: choice.hostedModelID, gpu: choice.gpu, estimate: estimate,
                                     uploadSummary: list.joined(separator: "; ")),
            choice: choice, uploads: list, decision: cloud.limitCheck(estimate), spentThisMonth: cloud.spentThisMonth + cloud.reservedUSD,
            monthlyLimit: appState.settings.cloudMonthlyLimitUSD, idleMinutes: appState.settings.cloudIdleMinutes)
        return true
    }
}

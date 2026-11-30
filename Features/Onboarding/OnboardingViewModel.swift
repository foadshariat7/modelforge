import Foundation
import Observation

/// Loads real metadata for each recommended starter model and starts downloads.
@Observable
final class OnboardingViewModel {
    enum CardState {
        case loading
        case ready(descriptor: ModelDescriptor, variant: WeightsVariant, architecture: ModelArchitecture, estimate: MemoryEstimate)
        case failed(String)
    }

    let recommendations: [StarterModel]
    let unavailable: [(MediaKind, UInt64)]
    private(set) var cards: [String: CardState] = [:]

    @ObservationIgnored private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
        recommendations = StarterModel.recommendations(for: appState.memoryBudget)
        unavailable = StarterModel.unavailableKinds(for: appState.memoryBudget)
    }

    func load() async {
        await withTaskGroup(of: Void.self) { group in
            for starter in recommendations where cards[starter.id] == nil || isFailed(starter) {
                cards[starter.id] = .loading
                group.addTask { @MainActor in await self.loadCard(starter) }
            }
        }
    }

    private func loadCard(_ starter: StarterModel) async {
        let source = appState.huggingFace
        do {
            let descriptor = try await source.fetchMetadata(id: starter.id)
            let report = await appState.weightsInspector.report(
                for: descriptor, urlForFile: { source.fileURL(for: descriptor, file: $0) }, headers: source.requestHeaders())
            let media = descriptor.task?.mediaKind ?? starter.media
            guard let index = MemoryEstimator.preferredVariantIndex(variants: report.variants, architecture: report.architecture,
                                                                     mediaKind: media, budget: appState.memoryBudget,
                                                                     modelName: descriptor.name) else {
                cards[starter.id] = .failed("No downloadable files found.")
                return
            }
            let variant = report.variants[index]
            let estimate = MemoryEstimator.estimate(variant: variant, architecture: report.architecture, mediaKind: media,
                                                    settings: .defaults(for: report.architecture, mediaKind: media, modelName: descriptor.name))
            cards[starter.id] = .ready(descriptor: descriptor, variant: variant, architecture: report.architecture, estimate: estimate)
        } catch {
            cards[starter.id] = .failed(error.localizedDescription)
        }
    }

    private func isFailed(_ starter: StarterModel) -> Bool {
        if case .failed? = cards[starter.id] { return true }
        return false
    }

    // MARK: Downloads

    func installedID(for starter: StarterModel) -> String? {
        guard case .ready(let descriptor, let variant, _, _)? = cards[starter.id] else { return nil }
        return InstalledModelID.make(descriptorID: descriptor.id, variantID: variant.id)
    }

    func download(_ starter: StarterModel) {
        guard case .ready(let descriptor, let variant, let architecture, _)? = cards[starter.id] else { return }
        let request = DownloadRequest.make(descriptor: descriptor, variant: variant, architecture: architecture,
                                           storage: appState.settings.storageDirectory)
        appState.downloads.enqueue(request)
    }

    /// Whether any starter model is installed (decides where "Start Creating" goes).
    var firstInstalledKind: MediaKind? {
        recommendations.first { starter in
            installedID(for: starter).map { appState.library.model(id: $0) != nil } ?? false
        }?.media
    }
}

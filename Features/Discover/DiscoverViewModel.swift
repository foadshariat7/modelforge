import Foundation
import Observation

/// Search state for the Discover screen plus lazily-loaded memory reports for
/// each result. Reports load as rows scroll into view, a few at a time.
@Observable
final class DiscoverViewModel {
    enum ReportState {
        case loading
        /// `descriptor` is the full metadata (files, license, revision).
        case loaded(descriptor: ModelDescriptor, report: WeightsReport)
        case failed(String)
    }

    var query = ModelSearchQuery() {
        didSet { if query != oldValue { scheduleSearch(debounce: query.text != oldValue.text) } }
    }
    var fitsMyMacOnly = false
    var selection: ModelDescriptor.ID?
    /// Where searches go (Hugging Face or Civitai).
    var sourceKind: ModelSourceKind = .huggingFace {
        didSet {
            guard sourceKind != oldValue else { return }
            cancelReports()
            results = []
            nextPage = nil
            selection = nil
            scheduleSearch(debounce: false)
        }
    }

    private(set) var results: [ModelDescriptor] = []
    private(set) var isSearching = false
    private(set) var isLoadingMore = false
    private(set) var errorMessage: String?
    private(set) var nextPage: URL?
    private(set) var reports: [ModelDescriptor.ID: ReportState] = [:]

    @ObservationIgnored private let sources: (ModelSourceKind) -> any ModelSource
    @ObservationIgnored private let inspector: ModelWeightsInspector
    @ObservationIgnored private let limiter = AsyncLimiter(limit: 6)
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var reportTasks: [ModelDescriptor.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var hasSearched = false

    init(sources: @escaping (ModelSourceKind) -> any ModelSource, inspector: ModelWeightsInspector) {
        self.sources = sources
        self.inspector = inspector
    }

    private var source: any ModelSource { sources(sourceKind) }

    /// Sources Discover can search.
    static let searchableSources: [ModelSourceKind] = [.huggingFace, .civitai]

    // MARK: Search

    func searchIfNeeded() {
        guard !hasSearched else { return }
        scheduleSearch(debounce: false)
    }

    func scheduleSearch(debounce: Bool) {
        hasSearched = true
        searchTask?.cancel()
        let query = self.query
        let source = self.source
        searchTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled, let self else { return }
            self.isSearching = true
            self.errorMessage = nil
            defer { if !Task.isCancelled { self.isSearching = false } }
            do {
                let page = try await source.search(query)
                guard !Task.isCancelled else { return }
                self.cancelReports()
                self.results = page.models
                self.nextPage = page.nextPage
                if let selection = self.selection, !page.models.contains(where: { $0.id == selection }) {
                    self.selection = nil
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.results = []
                self.nextPage = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func loadMore() {
        guard let url = nextPage, !isLoadingMore, !isSearching else { return }
        isLoadingMore = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isLoadingMore = false }
            do {
                let page = try await self.source.nextPage(url)
                let existing = Set(self.results.map(\.id))
                self.results.append(contentsOf: page.models.filter { !existing.contains($0.id) })
                self.nextPage = page.nextPage
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Reports

    /// Starts loading the memory report for a row (no-op if already loading or loaded).
    func ensureReport(for model: ModelDescriptor) {
        if let state = reports[model.id], !(state.isFailure) { return }
        reports[model.id] = .loading
        let source = sources(model.source)
        let inspector = self.inspector
        let limiter = self.limiter
        reportTasks[model.id] = Task { [weak self] in
            do {
                let (descriptor, report) = try await limiter.run {
                    try Task.checkCancellation()
                    // Civitai, link and local descriptors arrive complete; Hugging Face
                    // search results need a metadata call for the file list.
                    let complete = !model.files.isEmpty && model.revision != nil
                    let descriptor = complete ? model : try await source.fetchMetadata(id: model.sourceID)
                    let report = await inspector.report(
                        for: descriptor,
                        urlForFile: { source.fileURL(for: descriptor, file: $0) },
                        headers: source.requestHeaders()
                    )
                    return (descriptor, report)
                }
                guard !Task.isCancelled else { return }
                self?.reports[model.id] = .loaded(descriptor: descriptor, report: report)
            } catch is CancellationError {
                self?.reports[model.id] = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.reports[model.id] = .failed(error.localizedDescription)
            }
        }
    }

    func retryReport(for model: ModelDescriptor) {
        reports[model.id] = nil
        ensureReport(for: model)
    }

    /// Drops cached states so a new token gets a chance at exact numbers.
    func refreshAfterCredentialsChange() {
        cancelReports()
        reports = [:]
    }

    private func cancelReports() {
        reportTasks.values.forEach { $0.cancel() }
        reportTasks = [:]
        reports = reports.filter { if case .loaded = $0.value { return true } else { return false } }
    }

    // MARK: Derived

    /// The default variant's estimate at default settings, as shown in the row.
    func summary(for id: ModelDescriptor.ID, budget: MemoryBudget) -> ModelEstimateSummary? {
        guard case .loaded(let descriptor, let report)? = reports[id] else { return nil }
        return ModelEstimateSummary(descriptor: descriptor, report: report, budget: budget)
    }

    func visibleResults(budget: MemoryBudget) -> [ModelDescriptor] {
        guard fitsMyMacOnly else { return results }
        return results.filter { model in
            guard let summary = summary(for: model.id, budget: budget) else { return true } // still loading
            return summary.tier != .insufficient
        }
    }

    var selectedModel: ModelDescriptor? {
        results.first { $0.id == selection }
    }

    // MARK: Versions and links

    /// Shows another Civitai version of a result in its place.
    func switchVersion(of model: ModelDescriptor, to version: ModelVersionRef) {
        guard version.id != model.sourceID, let index = results.firstIndex(where: { $0.id == model.id }) else { return }
        var stub = model
        stub.sourceID = version.id
        stub.files = []
        stub.revision = nil
        stub.architecture = CivitaiAPI.architecture(baseModel: version.baseModel)
        results[index] = stub
        selection = stub.id
        ensureReport(for: stub)
    }

    /// Resolves a pasted link (Hugging Face or Civitai page, or a direct file URL),
    /// shows it at the top of the results and selects it.
    func addLink(_ text: String) async throws {
        guard let link = ModelLink.parse(text) else { throw URLModelSource.LinkError.notHTTPS }
        let descriptor: ModelDescriptor
        switch link {
        case .huggingFace(let repoID, let file):
            var repo = try await sources(.huggingFace).fetchMetadata(id: repoID)
            // A link to one file means that file (with the Hub's checksum), not the whole repo.
            if let file, repo.files.contains(where: { $0.path == file }) {
                repo.files = repo.files.filter { $0.path == file }
            }
            descriptor = repo
        case .civitai(let id): descriptor = try await sources(.civitai).fetchMetadata(id: id)
        case .direct(let url):
            guard let urlSource = sources(.url) as? URLModelSource else { return }
            descriptor = try await urlSource.describe(url)
        }
        results.removeAll { $0.id == descriptor.id }
        results.insert(descriptor, at: 0)
        reports[descriptor.id] = nil
        selection = descriptor.id
        ensureReport(for: descriptor)
    }
}

extension DiscoverViewModel.ReportState {
    var isFailure: Bool { if case .failed = self { return true } else { return false } }
}

/// What a row shows: the preferred variant's estimate at default settings.
nonisolated struct ModelEstimateSummary {
    let variantIndex: Int
    let variant: WeightsVariant
    let estimate: MemoryEstimate
    let tier: CompatibilityTier
    let architecture: ModelArchitecture

    init?(descriptor: ModelDescriptor, report: WeightsReport, budget: MemoryBudget) {
        let media = descriptor.task?.mediaKind ?? report.architecture.mediaKind
        guard let index = MemoryEstimator.preferredVariantIndex(
            variants: report.variants, architecture: report.architecture, mediaKind: media, budget: budget,
            modelName: descriptor.name
        ) else { return nil }
        variantIndex = index
        variant = report.variants[index]
        architecture = report.architecture
        estimate = MemoryEstimator.estimate(
            variant: variant, architecture: report.architecture, mediaKind: media,
            settings: .defaults(for: report.architecture, mediaKind: media, modelName: descriptor.name)
        )
        tier = budget.tier(for: estimate)
    }
}

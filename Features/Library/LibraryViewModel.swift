import Foundation
import Observation

/// Update checks and updates for installed models.
@Observable
final class LibraryViewModel {
    private(set) var isCheckingUpdates = false
    private(set) var lastChecked: Date?
    var errorMessage: String?

    @ObservationIgnored private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
    }

    /// Compares each installed model's revision with the source's latest.
    func checkForUpdates() async {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        defer { isCheckingUpdates = false; lastChecked = .now }
        let limiter = AsyncLimiter(limit: 4)
        let targets: [(String, ModelSourceKind, String, String?)] = appState.library.models.compactMap { model in
            // Hugging Face repos change in place; Civitai versions are immutable,
            // and models from links or local files can't be re-read.
            guard let descriptor = model.descriptor, descriptor.source == .huggingFace else { return nil }
            return (model.id, descriptor.source, descriptor.sourceID, descriptor.revision)
        }
        var failures = 0
        await withTaskGroup(of: (String, String?, Bool).self) { group in
            for (id, kind, sourceID, installed) in targets {
                let source = appState.source(for: kind)
                group.addTask {
                    do {
                        let latest = try await limiter.run { try await source.fetchMetadata(id: sourceID).revision }
                        return (id, latest != nil && latest != installed ? latest : nil, true)
                    } catch {
                        return (id, nil, false)
                    }
                }
            }
            for await (id, newer, ok) in group {
                if !ok { failures += 1; continue }
                if let model = appState.library.model(id: id) {
                    appState.library.setAvailableRevision(newer, for: model)
                }
            }
        }
        errorMessage = failures > 0 ? "Couldn\u{2019}t check \(failures) model\(failures == 1 ? "" : "s") for updates. Check your connection." : nil
    }

    /// Downloads the latest revision of the same version into the model's folder.
    /// Unchanged files (same size, already verified) are kept, so only changes download.
    func update(_ model: InstalledModel) async {
        guard let installed = model.descriptor, let variant = model.variant else { return }
        let source = appState.source(for: installed.source)
        do {
            let latest = try await source.fetchMetadata(id: installed.sourceID)
            let report = await appState.weightsInspector.report(
                for: latest, urlForFile: { source.fileURL(for: latest, file: $0) }, headers: source.requestHeaders())
            guard let match = report.variants.first(where: { $0.id == variant.id }) else {
                errorMessage = "\(installed.name): the \(variant.label) version no longer exists in the latest revision."
                return
            }
            let request = DownloadRequest.make(descriptor: latest, variant: match, architecture: report.architecture,
                                               storage: appState.settings.storageDirectory, replacing: model)
            appState.downloads.enqueue(request)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

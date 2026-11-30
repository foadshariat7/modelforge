import Foundation
import Observation

/// What the image engine holds in memory (Phase 5): models kept loaded so the next run starts
/// fast, several at once within the memory budget. My Mac lists them; the Image screen shows
/// whether the chosen model is loaded.
@MainActor
@Observable
final class LoadedModels {
    struct Row: Identifiable, Equatable {
        var object: LoadedEngineObject
        /// The Library's name for it, or the folder name.
        var name: String
        var modelID: String?
        var id: String { object.handle }
        var kindTitle: String { object.kind == "vae" ? "VAE" : object.kind == "controlnet" ? "ControlNet" : "Model" }
    }

    /// Models in memory, most recently used first.
    private(set) var rows: [Row] = []
    /// Intermediate results of running workflows (encoded prompts, latents).
    private(set) var runObjectBytes: UInt64 = 0
    private(set) var lastUpdated: Date?

    /// Reads the engine (screenshots substitute sample rows).
    @ObservationIgnored var fetch: () async -> [LoadedEngineObject]
    @ObservationIgnored private let releaseModels: ([String]) async -> Void
    @ObservationIgnored private let releaseAllModels: () async -> Void
    @ObservationIgnored private let library: ModelLibrary

    init(library: ModelLibrary, fetch: @escaping () async -> [LoadedEngineObject], release: @escaping ([String]) async -> Void,
         releaseAll: @escaping () async -> Void) {
        self.library = library
        self.fetch = fetch
        self.releaseModels = release
        self.releaseAllModels = releaseAll
    }

    convenience init(library: ModelLibrary, backend: PyTorchBackend) {
        self.init(library: library, fetch: { await backend.loadedObjects() }, release: { await backend.release(models: $0) },
                  releaseAll: { await backend.unload() })
    }

    var totalBytes: UInt64 { rows.reduce(0) { $0 + $1.object.bytes } }

    func refresh() async {
        let objects = await fetch()
        let byFolder = Dictionary(library.models.map { ($0.folderURL.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        rows = objects.filter(\.isModel).map { object in
            let installed = object.path.flatMap { byFolder[URL(fileURLWithPath: $0).standardizedFileURL.path] }
            let name = installed?.descriptor?.name ?? object.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? object.kind
            return Row(object: object, name: name, modelID: installed?.id)
        }
        runObjectBytes = objects.filter { !$0.isModel }.reduce(0) { $0 + $1.bytes }
        lastUpdated = .now
    }

    /// The loaded copy of a model, if it's in memory.
    func row(forModel id: String?) -> Row? {
        guard let id else { return nil }
        return rows.first { $0.modelID == id && $0.object.kind == "pipeline" }
    }

    func release(_ row: Row) async {
        await releaseModels([row.object.handle])
        await refresh()
    }

    func releaseAll() async {
        await releaseAllModels()
        await refresh()
    }
}

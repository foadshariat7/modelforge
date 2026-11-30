import Foundation

extension StaticModelCatalog {
    /// A snapshot of the installed models, with the engine's own support verdict for each, so
    /// workflow validation uses exactly the checks the workspaces use.
    @MainActor
    static func library(_ library: ModelLibrary, backend: any InferenceBackend) -> StaticModelCatalog {
        StaticModelCatalog(models: library.models.compactMap { installed in
            guard let runnable = RunnableModel(installed) else { return nil }
            return WorkflowModelInfo(id: runnable.id, name: runnable.name, architecture: runnable.architecture,
                                     mediaKind: runnable.mediaKind, task: runnable.task, isLoRA: runnable.isLoRA,
                                     support: runnable.isLoRA ? .supported : backend.support(for: runnable))
        })
    }
}

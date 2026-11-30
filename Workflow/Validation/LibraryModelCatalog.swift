import Foundation

extension StaticModelCatalog {
    /// A snapshot of the installed models, with the engine's own support verdict for each, so
    /// workflow validation uses exactly the checks the workspaces use.
    @MainActor
    static func library(_ library: ModelLibrary, backend: any InferenceBackend) -> StaticModelCatalog {
        StaticModelCatalog(models: library.models.compactMap { installed in
            guard let runnable = RunnableModel(installed) else { return nil }
            let profile = runnable.profile
            var taskSupport: [ModelTask: BackendSupport] = [:]
            let addOn = runnable.isLoRA || profile.category.isAddOn
            if let engine = backend as? PyTorchBackend, !addOn {
                for task in profile.tasks { taskSupport[task] = engine.support(for: runnable, task: task) }
            }
            return WorkflowModelInfo(id: runnable.id, name: runnable.name,
                                     architecture: runnable.isLoRA ? runnable.loraBase : runnable.architecture,
                                     mediaKind: runnable.mediaKind, task: runnable.task, isLoRA: runnable.isLoRA,
                                     support: addOn ? .supported : backend.support(for: runnable),
                                     category: runnable.isLoRA ? .lora : profile.category, tasks: runnable.isLoRA ? [] : profile.tasks,
                                     taskSupport: taskSupport,
                                     baseArchitecture: runnable.isLoRA ? nil : profile.baseArchitecture,
                                     videoVariant: runnable.mediaKind == .video && !addOn ? VideoFamilies.variant(for: runnable) : nil)
        })
    }
}

import Foundation

/// Curated parameter counts for popular models (`Resources/known-models.json`).
///
/// Two uses:
/// - **Last-resort estimates** when neither headers nor a file listing is available.
/// - **Filling gaps**: single-file checkpoints often contain only the diffusion
///   model, but running it still needs the family's text encoders and VAE.
///
/// TODO(Milestone 10): fetch an updated copy from a hosted URL (signed, with the
/// bundled file as fallback) so estimates can improve without an app update.
nonisolated struct KnownModels: Sendable {
    struct Component: Decodable, Sendable {
        var name: String
        var role: ComponentRole
        var parameters: UInt64
    }

    struct Model: Decodable, Sendable {
        var architecture: ModelArchitecture
        var components: [Component]
    }

    private struct File: Decodable {
        var version: Int
        var architectures: [String: [Component]]
        var models: [String: Model]
    }

    var architectures: [ModelArchitecture: [Component]]
    var models: [String: Model]

    /// Loaded once from the app bundle.
    static let bundled: KnownModels = {
        guard let url = Bundle.main.url(forResource: "known-models", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let parsed = try? KnownModels(jsonData: data)
        else { return KnownModels(architectures: [:], models: [:]) }
        return parsed
    }()

    init(architectures: [ModelArchitecture: [Component]], models: [String: Model]) {
        self.architectures = architectures
        self.models = models
    }

    init(jsonData: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: jsonData)
        var architectures: [ModelArchitecture: [Component]] = [:]
        for (key, components) in file.architectures {
            if let architecture = ModelArchitecture(rawValue: key) { architectures[architecture] = components }
        }
        self.architectures = architectures
        self.models = file.models
    }

    /// Text encoders and VAE a family needs besides its diffusion model.
    func auxiliaryComponents(for architecture: ModelArchitecture) -> [ComponentWeights] {
        (architectures[architecture] ?? []).map { $0.weights }
    }

    /// A complete community-estimate variant for a known repo.
    func variant(forRepo repoID: String) -> (ModelArchitecture, WeightsVariant)? {
        guard let model = models[repoID] ?? models.first(where: { $0.key.caseInsensitiveCompare(repoID) == .orderedSame })?.value
        else { return nil }
        var components = model.components.map(\.weights)
        let roles = Set(components.map(\.role))
        for extra in auxiliaryComponents(for: model.architecture) where !roles.contains(extra.role) {
            components.append(extra)
        }
        let variant = WeightsVariant(
            id: "known", label: "Typical configuration", files: [], components: components,
            notes: ["Based on published parameter counts for this model."]
        )
        return (model.architecture, variant)
    }
}

extension KnownModels.Component {
    nonisolated var weights: ComponentWeights {
        // Stored at 16-bit, the common distribution format.
        ComponentWeights(name: name, role: role, parameterCount: parameters, storedBytes: parameters * 2,
                         bytesByDType: ["BF16": parameters * 2], confidence: .community)
    }
}

import Foundation

/// Builds a `WeightsReport` for a model using the most accurate data available,
/// in the order spec §3.3 prescribes:
///
/// 1. **Exact**: safetensors headers via HTTP range requests (GGUF: file size,
///    which is the weights' size, since GGUF stores tensors at their final precision).
/// 2. **Hub metadata**: per-file sizes from the listing when headers are unavailable
///    (gated repo without access, pickle files, network errors).
/// 3. **File size × precision**: the same listing, converted to parameters.
/// 4. **Known-model table**: when there's no usable file listing at all.
///
/// Results are cached per model revision; reports never change for a fixed commit.
actor ModelWeightsInspector {
    private let reader: RemoteSafetensorsReader
    private let knownModels: KnownModels
    private var cache: [String: WeightsReport] = [:]
    private var inFlight: [String: Task<WeightsReport, Never>] = [:]

    /// Cap on header-read variants per model (GGUF-style repos can list dozens).
    static let maxVariantsWithHeaders = 8
    /// Names kept per component for family detection. Single-file checkpoints list the
    /// text encoder first (sd_turbo: the UNet's names start at index 543), so keep them all.
    static let maxTensorNames = 20_000

    init(http: HTTPClient = URLSessionHTTPClient(), knownModels: KnownModels = .bundled) {
        self.reader = RemoteSafetensorsReader(http: http)
        self.knownModels = knownModels
    }

    /// - Parameters:
    ///   - descriptor: must include `files` (from `fetchMetadata`).
    ///   - urlForFile: where to range-read each file.
    ///   - headers: auth headers for those URLs.
    func report(
        for descriptor: ModelDescriptor,
        urlForFile: @escaping @Sendable (ModelFile) -> URL,
        headers: [String: String]
    ) async -> WeightsReport {
        // The file count tells a whole repo from one file picked out of it (a pasted file link).
        let key = "\(descriptor.id)@\(descriptor.revision ?? "latest")#\(descriptor.files.count)#\(headers.isEmpty ? "anon" : "auth")"
        if let cached = cache[key] { return cached }
        if let running = inFlight[key] { return await running.value }

        let reader = self.reader
        let knownModels = self.knownModels
        let task = Task {
            await Self.buildReport(descriptor: descriptor, reader: reader, knownModels: knownModels,
                                   urlForFile: urlForFile, headers: headers)
        }
        inFlight[key] = task
        let report = await task.value
        inFlight[key] = nil
        cache[key] = report
        return report
    }

    // MARK: - Building

    private static func buildReport(
        descriptor: ModelDescriptor,
        reader: RemoteSafetensorsReader,
        knownModels: KnownModels,
        urlForFile: @escaping @Sendable (ModelFile) -> URL,
        headers: [String: String]
    ) async -> WeightsReport {
        let hasModelIndex = descriptor.files.contains { $0.path == "model_index.json" }

        // model_index.json says exactly which folders the pipeline uses. Fetch it
        // while header reads for the likely components are already running.
        async let indexedComponents: Set<String>? = {
            guard let indexFile = descriptor.files.first(where: { $0.path == "model_index.json" }) else { return nil }
            return await readPipelineComponents(url: urlForFile(indexFile), reader: reader, headers: headers)
        }()

        let guessedPlans = WeightsLayoutResolver.resolve(files: descriptor.files, hasModelIndex: hasModelIndex)
        var results = await inspectAll(guessedPlans, reader: reader, urlForFile: urlForFile, headers: headers)

        var plans = guessedPlans
        if let listed = await indexedComponents {
            plans = WeightsLayoutResolver.resolve(files: descriptor.files, hasModelIndex: true, pipelineComponents: listed)
            let missing = plans.filter { plan in plan.components.contains { results[ComponentKey($0)] == nil } }
            if !missing.isEmpty {
                let extra = await inspectAll(missing, reader: reader, urlForFile: urlForFile, headers: headers)
                results.merge(extra) { current, _ in current }
            }
        }

        guard !plans.isEmpty else {
            if let (architecture, variant) = knownModels.variant(forRepo: descriptor.sourceID) {
                return WeightsReport(architecture: architecture, variants: [variant],
                                     sourceDescription: "Community figures (no weight files listed)")
            }
            return WeightsReport(architecture: descriptor.architecture, variants: [],
                                 sourceDescription: "No model weight files found in this repository")
        }

        var variants: [WeightsVariant] = []
        var tensorNames: [String] = []
        var loraTensorNames: [String] = []
        var loraDim: UInt64?
        var sawUnauthorized = false

        for plan in plans {
            var components: [ComponentWeights] = []
            var isLoRA = !plan.components.isEmpty
            for component in plan.components {
                guard let result = results[ComponentKey(component)] else { continue }
                components.append(contentsOf: result.weights)
                if result.isLoRA {
                    loraTensorNames.append(contentsOf: result.tensorNames.prefix(Self.maxTensorNames))
                    loraDim = loraDim ?? result.loraCrossAttentionDim
                } else {
                    tensorNames.append(contentsOf: result.tensorNames.prefix(Self.maxTensorNames))
                    isLoRA = false
                }
                if result.unauthorized { sawUnauthorized = true }
            }
            variants.append(WeightsVariant(id: plan.id, label: plan.label, files: plan.files,
                                           components: components, notes: [], isLoRA: isLoRA))
        }

        var architecture = ArchitectureDetector.detect(
            pipelineClass: descriptor.pipelineClassName, repoID: descriptor.sourceID,
            tags: descriptor.tags, tensorNames: tensorNames
        )
        if variants.allSatisfy(\.isLoRA), architecture == .unknown,
           let base = ArchitectureDetector.fromLoRA(crossAttentionDim: loraDim, tensorNames: loraTensorNames) {
            architecture = base
        }
        // SD 2.x uses the same pipeline class as SD 1.5 but a much larger text
        // encoder (OpenCLIP-H, ~340M vs CLIP-L's 123M parameters).
        if architecture == .sd15,
           variants.contains(where: { $0.components.contains { $0.role == .textEncoder && $0.parameterCount > 250_000_000 } }) {
            architecture = .sd2
        }

        // Single-file checkpoints often hold only the diffusion model; running it
        // still needs the family's text encoders and VAE.
        let auxiliary = knownModels.auxiliaryComponents(for: architecture)
        if !auxiliary.isEmpty {
            for index in variants.indices where variants[index].id != "pipeline" && !variants[index].isLoRA {
                let present = Set(variants[index].components.map(\.role))
                let missing = auxiliary.filter { !present.contains($0.role) }
                guard !missing.isEmpty else { continue }
                variants[index].components.append(contentsOf: missing)
                let names = Set(missing.map { $0.role == .vae ? "VAE" : "text encoders" }).sorted().joined(separator: " and ")
                variants[index].notes.append("This file doesn\u{2019}t include the \(names); the estimate adds typical \(architecture.title) ones, which are downloaded separately.")
            }
        }

        var source: String
        if !variants.isEmpty, variants.allSatisfy(\.isLoRA) {
            return WeightsReport(architecture: architecture, variants: variants,
                                 sourceDescription: "LoRA adapter for \(architecture == .unknown ? "an unknown base model" : architecture.title)")
        }
        switch variants.map(\.confidence).max() ?? .community {
        case .exact: source = "Read from safetensors headers (no full download)"
        case .fileSize: source = "Hub file sizes"
        case .community: source = "Community figures"
        }
        if sawUnauthorized {
            source += ". Exact numbers need access: accept the license on Hugging Face and add a token in Settings."
        }
        return WeightsReport(architecture: architecture, variants: variants, sourceDescription: source)
    }

    /// Component folder names from `model_index.json`: keys whose value is
    /// `["library", "ClassName"]` with a non-null class. Returns nil if unreadable.
    static func readPipelineComponents(url: URL, reader: RemoteSafetensorsReader, headers: [String: String]) async -> Set<String>? {
        if url.isFileURL { return (try? Data(contentsOf: url)).flatMap(parsePipelineComponents) }
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (data, response) = try? await reader.http.send(request, maxBytes: 256 * 1024),
              (200..<300).contains(response.statusCode)
        else { return nil }
        return parsePipelineComponents(data)
    }

    static func parsePipelineComponents(_ data: Data) -> Set<String>? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let names = object.compactMap { key, value -> String? in
            guard !key.hasPrefix("_"), let pair = value as? [Any], pair.count == 2, pair[1] is String else { return nil }
            return key
        }
        return names.isEmpty ? nil : Set(names)
    }

    /// Identifies a component by its files, so results can be reused across plans.
    private struct ComponentKey: Hashable {
        var name: String
        var paths: [String]
        init(_ component: VariantPlan.Component) {
            name = component.name
            paths = component.files.map(\.path)
        }
    }

    /// Inspects every component of every plan concurrently. Only the first
    /// `maxVariantsWithHeaders` plans get header reads; the rest use file sizes.
    private static func inspectAll(
        _ plans: [VariantPlan],
        reader: RemoteSafetensorsReader,
        urlForFile: @escaping @Sendable (ModelFile) -> URL,
        headers: [String: String]
    ) async -> [ComponentKey: ComponentResult] {
        await withTaskGroup(of: (ComponentKey, ComponentResult).self) { group in
            var seen = Set<ComponentKey>()
            for (index, plan) in plans.enumerated() {
                for component in plan.components where seen.insert(ComponentKey(component)).inserted {
                    let readHeaders = index < maxVariantsWithHeaders
                    group.addTask {
                        (ComponentKey(component),
                         await inspect(component, readHeaders: readHeaders, reader: reader, urlForFile: urlForFile, headers: headers))
                    }
                }
            }
            var results: [ComponentKey: ComponentResult] = [:]
            for await (key, result) in group { results[key] = result }
            return results
        }
    }

    private struct ComponentResult: Sendable {
        var weights: [ComponentWeights]
        var tensorNames: [String]
        var unauthorized: Bool
        var isLoRA = false
        var loraCrossAttentionDim: UInt64?
    }

    private static func inspect(
        _ component: VariantPlan.Component,
        readHeaders: Bool,
        reader: RemoteSafetensorsReader,
        urlForFile: @escaping @Sendable (ModelFile) -> URL,
        headers: [String: String]
    ) async -> ComponentResult {
        let format = component.files.first?.format ?? .other

        if format == .gguf {
            return ComponentResult(weights: [ggufWeights(component)], tensorNames: [], unauthorized: false)
        }

        if format == .safetensors, readHeaders {
            do {
                let tensors = try await withThrowingTaskGroup(of: [SafetensorsHeader.Tensor].self) { group in
                    for file in component.files {
                        group.addTask { try await reader.readHeader(at: urlForFile(file), headers: headers).tensors }
                    }
                    var all: [SafetensorsHeader.Tensor] = []
                    for try await part in group { all.append(contentsOf: part) }
                    return all
                }
                if component.isSingleFileCheckpoint, SafetensorsSummarizer.isLoRA(tensors) {
                    var lora = SafetensorsSummarizer.component(name: "lora", role: .other, tensors: tensors)
                    lora.loraTargetDimensionSum = 0
                    return ComponentResult(weights: [lora], tensorNames: tensors.map(\.name), unauthorized: false,
                                           isLoRA: true, loraCrossAttentionDim: SafetensorsSummarizer.loraCrossAttentionDim(tensors))
                }
                let weights = component.isSingleFileCheckpoint
                    ? SafetensorsSummarizer.splitSingleFile(tensors)
                    : [SafetensorsSummarizer.component(name: component.name, role: component.role, tensors: tensors)]
                return ComponentResult(weights: weights, tensorNames: tensors.map(\.name), unauthorized: false)
            } catch {
                let unauthorized = (error as? ModelSourceError) == .unauthorized
                return ComponentResult(weights: [fileSizeWeights(component)], tensorNames: [], unauthorized: unauthorized)
            }
        }

        return ComponentResult(weights: [fileSizeWeights(component)], tensorNames: [], unauthorized: false)
    }

    static func ggufWeights(_ component: VariantPlan.Component) -> ComponentWeights {
        let size = component.files.reduce(0) { $0 + $1.sizeBytes }
        let label = WeightsLayoutResolver.ggufQuantization(in: component.files.first?.fileName ?? "")
        let bits = WeightsLayoutResolver.ggufBitsPerWeight(label)
        let quantized = bits < 16
        return ComponentWeights(
            name: component.name, role: component.role,
            parameterCount: UInt64(Double(size) * 8 / bits),
            storedBytes: size, bytesByDType: [label ?? "GGUF": size],
            isQuantized: quantized, quantizedLabel: label,
            // GGUF tensors are stored at the size they load at.
            confidence: .exact
        )
    }

    /// Parameters inferred from size and the precision hinted by the file name.
    static func fileSizeWeights(_ component: VariantPlan.Component) -> ComponentWeights {
        let size = component.files.reduce(0) { $0 + $1.sizeBytes }
        let names = component.files.map { $0.fileName.lowercased() }.joined(separator: " ")
        let bytesPerParameter: Double
        let dtype: String
        if names.contains("fp32") || names.contains("f32") { bytesPerParameter = 4; dtype = "F32" }
        else if names.contains("fp8") || names.contains("int8") || names.contains("q8") { bytesPerParameter = 1; dtype = "F8_E4M3" }
        else if names.contains("nf4") || names.contains("4bit") || names.contains("int4") { bytesPerParameter = 0.5625; dtype = "U8" }
        else { bytesPerParameter = 2; dtype = names.contains("bf16") ? "BF16" : "F16" }
        let quantized = bytesPerParameter < 1
        return ComponentWeights(
            name: component.name, role: component.role,
            parameterCount: UInt64(Double(size) / bytesPerParameter),
            storedBytes: size, bytesByDType: [dtype: size],
            isQuantized: quantized, quantizedLabel: quantized ? "4-bit" : nil,
            confidence: .fileSize
        )
    }
}

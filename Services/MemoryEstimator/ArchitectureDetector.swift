import Foundation

/// Identifies a model's family from whatever is available: the diffusers
/// pipeline class, repo id and tags, or tensor names inside a checkpoint.
nonisolated enum ArchitectureDetector {
    /// From `model_index.json`'s `_class_name` (also exposed by the HF API as `config.diffusers._class_name`).
    static func fromPipelineClass(_ className: String?) -> ModelArchitecture? {
        guard let name = className?.lowercased() else { return nil }
        let rules: [(String, ModelArchitecture)] = [
            ("flux2", .flux2), ("flux", .flux1),
            ("stablediffusion3", .sd3),
            ("stablediffusionxl", .sdxl),
            ("wan", .wan), ("ltx2", .ltx2), ("ltx", .ltxVideo), ("cogvideox", .cogVideoX), ("hunyuanvideo", .hunyuanVideo),
            ("stableaudio", .stableAudio), ("audioldm2", .audioLDM2), ("musicgen", .musicGen),
            ("stablediffusion", .sd15),
        ]
        return rules.first { name.contains($0.0) }?.1
    }

    /// From repo id, tags and library. Checks more specific names first.
    static func fromNames(repoID: String, tags: [String]) -> ModelArchitecture? {
        let haystack = ([repoID] + tags).joined(separator: " ").lowercased()
        let rules: [(String, ModelArchitecture)] = [
            ("flux.2", .flux2), ("flux-2", .flux2), ("flux2", .flux2),
            ("flux", .flux1),
            ("stable-diffusion-3", .sd3), ("sd3", .sd3),
            ("sdxl", .sdxl), ("stable-diffusion-xl", .sdxl),
            ("stable-diffusion-2", .sd2), ("sd2", .sd2),
            ("hunyuanvideo", .hunyuanVideo), ("hunyuan-video", .hunyuanVideo),
            ("cogvideox", .cogVideoX),
            ("ltx-2", .ltx2), ("ltx2", .ltx2), ("ltx25", .ltx2), ("ltx-video", .ltxVideo), ("ltxv", .ltxVideo), ("ltx", .ltxVideo),
            ("wan2", .wan), ("wan-", .wan), ("wan_", .wan),
            ("musicgen", .musicGen),
            ("stable-audio", .stableAudio),
            ("ace-step", .aceStep), ("acestep", .aceStep),
            ("audioldm", .audioLDM2),
            ("stable-diffusion-v1", .sd15), ("stable-diffusion-1", .sd15), ("sd-1.5", .sd15), ("sd15", .sd15), ("v1-5", .sd15),
        ]
        return rules.first { haystack.contains($0.0) }?.1
    }

    /// From tensor names in a single-file checkpoint.
    static func fromTensorNames(_ names: [String]) -> ModelArchitecture? {
        func any(_ prefix: String) -> Bool { names.contains { $0.hasPrefix(prefix) || $0.contains("." + prefix) } }
        if any("double_blocks.") && any("single_blocks.") { return .flux1 }
        if any("joint_blocks.") { return .sd3 }
        if any("conditioner.embedders.1.") { return .sdxl }
        // OpenCLIP-H text encoder: SD 2.x (LDM layout or the newer SGM layout, e.g. sd_turbo).
        if any("model.diffusion_model.input_blocks."), any("cond_stage_model.model.") || any("conditioner.embedders.0.model.") { return .sd2 }
        if any("model.diffusion_model.input_blocks.") && any("cond_stage_model.") { return .sd15 }
        if any("model.diffusion_model.input_blocks.") || any("input_blocks.1.1.transformer_blocks.") { return .sd15 }
        return nil
    }

    /// Base family of a LoRA from its tensors.
    static func fromLoRA(crossAttentionDim: UInt64?, tensorNames: [String]) -> ModelArchitecture? {
        switch crossAttentionDim {
        case 768?: return .sd15
        case 1024?: return .sd2
        case 2048?: return .sdxl
        default: break
        }
        if tensorNames.contains(where: { $0.contains("single_transformer_blocks") || $0.contains("double_blocks") }) { return .flux1 }
        if tensorNames.contains(where: { $0.contains("lora_te2") || $0.contains("text_encoder_2") }) { return .sdxl }
        return nil
    }

    static func detect(pipelineClass: String?, repoID: String, tags: [String], tensorNames: [String] = []) -> ModelArchitecture {
        fromPipelineClass(pipelineClass)
            ?? fromNames(repoID: repoID, tags: tags)
            ?? fromTensorNames(tensorNames)
            ?? .unknown
    }
}

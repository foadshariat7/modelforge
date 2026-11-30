import AppKit
import SwiftUI

/// Everything known about one installed model (spec §8.2): what it is, where it runs and why not,
/// what fits it, whether its files are intact, and which workflows use it.
struct ModelDetailsPanel: View {
    @Environment(AppState.self) private var appState
    let model: InstalledModel
    /// Profiles of the whole Library, with Wan 2.2 experts paired.
    let profiles: [String: ModelProfile]
    let viewModel: LibraryViewModel?
    let onDelete: () -> Void
    @State private var usedBy: [String] = []

    var body: some View {
        let profile = profiles[model.id] ?? model.profile
        Form {
            if let profile {
                about(profile)
                runsOn(profile)
                fits(profile)
                if let experts = profile.experts { expertsSection(experts, profile: profile) }
            }
            files
            usage
            if let profile, !profile.notes.isEmpty {
                Section("Notes") { ForEach(profile.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) } }
            }
            Section {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.folderURL]) }
                Button(ModelLibrary.removesFiles(model) ? "Move to Trash\u{2026}" : "Remove from Library\u{2026}", role: .destructive, action: onDelete)
            }
        }
        .formStyle(.grouped)
        .task(id: model.id) {
            let id = model.id, folder = appState.settings.workflowsDirectory
            usedBy = await Task.detached(priority: .utility) { WorkflowUsage.workflows(using: id, in: folder) }.value
        }
    }

    // MARK: Sections

    private func about(_ profile: ModelProfile) -> some View {
        Section {
            LabeledContent("Kind", value: profile.category.title)
            if profile.categoryConfidence == .guess {
                Text("ModelForge couldn\u{2019}t tell from the files what this is; it\u{2019}s treated as a model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if profile.category.isBaseModel {
                LabeledContent("Family", value: profile.familyTitle)
                if !profile.tasks.isEmpty { LabeledContent("Makes", value: profile.tasks.map(\.shortTitle).joined(separator: ", ")) }
                if let size = profile.sizeLabel { LabeledContent("Size", value: size) }
            } else if let base = profile.baseArchitecture {
                LabeledContent("Made for", value: base.title)
            }
            LabeledContent("Layout", value: profile.isPipeline ? "Diffusers pipeline" : (profile.format.map { "Single \($0.title) file" } ?? "Files"))
            LabeledContent("Weights", value: profile.quantization.label)
            LabeledContent("On disk", value: ByteFormatting.string(UInt64(max(0, model.diskBytes))))
            if profile.category.isBaseModel, let variant = model.variant {
                let media = profile.mediaKind
                let estimate = MemoryEstimator.estimate(variant: variant, architecture: model.architecture, mediaKind: media,
                                                        settings: .defaults(for: model.architecture, mediaKind: media, modelName: profile.name))
                LabeledContent("Memory") {
                    HStack(spacing: 6) {
                        Text(ByteFormatting.estimate(estimate.recommendedBytes)).monospacedDigit()
                        CompatibilityBadge(tier: appState.memoryBudget.tier(for: estimate), style: .compact)
                    }
                }
            }
            if let source = profile.source { LabeledContent("Source", value: source.title) }
            if let license = profile.license {
                LabeledContent("License") {
                    if let url = license.url { Link(license.displayName, destination: url) } else { Text(license.displayName) }
                }
            }
            if let revision = model.descriptor?.revision { LabeledContent("Version", value: String(revision.prefix(12))).help(revision) }
            LabeledContent("Added", value: model.installedAt.formatted(date: .abbreviated, time: .omitted))
            LabeledContent("Last used", value: model.lastUsedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
        } header: {
            Text(profile.name).font(.headline)
        }
    }

    @ViewBuilder
    private func runsOn(_ profile: ModelProfile) -> some View {
        Section("Runs on") {
            if profile.category == .lora {
                Text("A LoRA runs with a \(profile.baseArchitecture?.title ?? "matching") model; see below.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let runnable = RunnableModel(model) {
                let mac = appState.imageBackend.support(for: runnable)
                verdict("This Mac", mac)
                if mac == .supported {
                    ForEach(profile.tasks, id: \.self) { task in
                        let perTask = appState.imageBackend.support(for: runnable, task: task)
                        if perTask != .supported { verdict(task.shortTitle, perTask) }
                    }
                }
                verdict("MLX engine", .unsupported("Not available yet."))
            }
        }
    }

    private func verdict(_ title: String, _ support: BackendSupport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch support {
            case .supported:
                Label("\(title): runs", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .unsupported(let reason):
                Label("\(title): can\u{2019}t run", systemImage: "xmark.circle").foregroundStyle(.secondary)
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func fits(_ profile: ModelProfile) -> some View {
        let all = appState.library.models.compactMap(RunnableModel.init)
        if profile.category == .lora, let me = RunnableModel(model) {
            let models = all.filter { $0.isSelectableBaseModel && $0.fits(lora: me) }
            Section("Works with") {
                if models.isEmpty {
                    Text("No installed model is made for \(profile.baseArchitecture?.title ?? "this LoRA\u{2019}s family").").foregroundStyle(.secondary)
                } else {
                    ForEach(models) { Text($0.name) }
                }
                if [.wan, .ltxVideo, .ltx2, .hunyuanVideo, .cogVideoX].contains(me.loraBase) {
                    Text("Video LoRAs are recognized, but ModelForge doesn\u{2019}t apply them yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if profile.category.isBaseModel, let me = RunnableModel(model), me.mediaKind == .image {
            let loras = all.filter { $0.isLoRA && me.fits(lora: $0) }
            if !loras.isEmpty {
                Section("LoRAs for this model") { ForEach(loras) { Text($0.name) } }
            }
        }
    }

    private func expertsSection(_ experts: ExpertInfo, profile: ModelProfile) -> some View {
        Section("Experts") {
            switch experts.layout {
            case .bothInPipeline:
                Text("Holds both Wan 2.2 experts: the high-noise expert shapes the start of each video, the low-noise expert the details.")
                    .font(.callout)
            case .single(let role):
                LabeledContent("This file", value: "\(role.title.capitalized) expert")
                if let partner = experts.pairedWith, let other = appState.library.model(id: partner) {
                    LabeledContent("Paired with", value: other.descriptor?.name ?? partner)
                } else {
                    Text("Its \(role.other.title) partner isn\u{2019}t installed.").foregroundStyle(.orange)
                }
            }
        }
    }

    private var files: some View {
        Section("Files") {
            let status = viewModel?.integrity[model.id]
            if let status {
                Label(status.title, systemImage: status.isProblem ? "exclamationmark.triangle.fill" : "checkmark.circle")
                    .foregroundStyle(status.isProblem ? .orange : .secondary)
                if status.isProblem { Text(status.message).font(.caption).foregroundStyle(.secondary) }
            }
            if let progress = viewModel?.verifying[model.id] {
                HStack {
                    ProgressView(value: progress).progressViewStyle(.linear)
                    Button("Cancel") { viewModel?.cancelVerify(model.id) }.buttonStyle(.borderless)
                }
            } else {
                Button("Verify Files") { viewModel?.verify(model) }
                    .disabled(status.map { if case .folderMissing = $0 { return true } else { return false } } ?? false)
                    .help("Re-read every file and compare it with the checksum published by the source")
            }
            if let message = viewModel?.verifyMessages[model.id] {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var usage: some View {
        if !usedBy.isEmpty {
            Section("Used by workflows") {
                ForEach(usedBy, id: \.self) { Text($0) }
            }
        }
    }
}

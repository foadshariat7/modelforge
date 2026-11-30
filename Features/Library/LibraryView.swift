import AppKit
import SwiftUI

/// Installed models, active downloads, and storage use.
struct LibraryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @State private var viewModel: LibraryViewModel?
    /// Remembered, so the details panel reopens on the same model.
    @AppStorage("library.selectedModel") private var selection: InstalledModel.ID?
    @State private var pendingDelete: InstalledModel?
    @State private var storage: StorageVolumeInfo?
    @State private var importCandidate: ImportCandidate?
    @State private var filter: LibraryFilter = .all
    @State private var search = ""
    /// Workflows that use the model about to be deleted.
    @State private var deleteUsage: [String] = []

    /// Profiles of every installed model, with Wan 2.2 experts paired across the Library.
    private var profiles: [String: ModelProfile] {
        let all = ExpertPairing.pair(appState.library.models.compactMap(\.profile))
        return Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func shown(_ profiles: [String: ModelProfile]) -> [InstalledModel] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return appState.library.models.filter { model in
            let profile = profiles[model.id]
            if !query.isEmpty {
                let text = [model.descriptor?.name ?? model.id, model.id, profile?.summary ?? "", profile?.quantization.label ?? ""]
                    .joined(separator: " ").lowercased()
                if !text.contains(query) { return false }
            }
            return filter.includes(model, profile: profile, status: viewModel?.integrity[model.id])
        }
    }

    var body: some View {
        let library = appState.library
        let downloads = appState.downloads

        VStack(spacing: 0) {
            summaryBar
            Divider()
            if let error = appState.storeError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).padding(10)
            }
            if let message = viewModel?.errorMessage {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("Dismiss") { viewModel?.errorMessage = nil }.buttonStyle(.borderless)
                }
                .padding(10)
            }

            if !downloads.jobs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Downloads").font(.headline)
                        Spacer()
                        if downloads.jobs.contains(where: { $0.state == .completed }) {
                            Button("Clear Completed") { downloads.clearCompleted() }.buttonStyle(.borderless)
                        }
                    }
                    // Bounded, so a long download list never pushes the library off screen.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(downloads.jobs) { job in
                                DownloadRowView(job: job)
                                if job.id != downloads.jobs.last?.id { Divider() }
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    .fixedSize(horizontal: false, vertical: downloads.jobs.count <= 2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.background.secondary)
                Divider()
            }

            if library.models.isEmpty {
                ContentUnavailableView {
                    Label("No Models Yet", systemImage: "books.vertical")
                } description: {
                    Text("Find a model in Discover. Each one shows whether it fits your Mac before you download it. Models already on this Mac can be imported.")
                } actions: {
                    Button("Browse Models") { navigate(.discover) }
                    Button("Import from This Mac\u{2026}") { chooseImport() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let profiles = self.profiles
                let models = shown(profiles)
                if models.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing Matches", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text(search.isEmpty ? "No installed model is in \u{201C}\(filter.title)\u{201D}." : "No installed model matches \u{201C}\(search)\u{201D}.")
                    } actions: {
                        Button("Show All") { filter = .all; search = "" }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    modelTable(models, profiles: profiles)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle("Library")
        .searchable(text: $search, placement: .toolbar, prompt: "Search models")
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let id = selection, let model = library.model(id: id) {
                ModelDetailsPanel(model: model, profiles: profiles, viewModel: viewModel) { requestDelete(model) }
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
            }
        }
        .toolbar {
            ToolbarItem {
                Picker("Show", selection: $filter) {
                    ForEach(LibraryFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .help("Show one kind of model, the ones that need attention, or the ones you haven\u{2019}t used lately")
            }
            ToolbarItem {
                Button { chooseImport() } label: {
                    Label("Import", systemImage: "square.and.arrow.down.on.square")
                }
                .help("Add a model file or folder that\u{2019}s already on this Mac")
            }
            ToolbarItem {
                Button {
                    Task { await viewModel?.checkForUpdates() }
                } label: {
                    Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(viewModel?.isCheckingUpdates ?? true || library.models.isEmpty)
                .help("Check installed models for newer versions")
            }
        }
        .sheet(item: $importCandidate) { LocalImportSheet(candidate: $0) }
        .confirmationDialog(deleteTitle, isPresented: deleteBinding, titleVisibility: .visible) {
            Button(pendingDelete.map(ModelLibrary.removesFiles) == false ? "Remove from Library" : "Move to Trash", role: .destructive) {
                if let model = pendingDelete {
                    do { try library.delete(model) } catch { viewModel?.errorMessage = error.localizedDescription }
                }
                pendingDelete = nil
            }
        } message: {
            let usage = deleteUsage.isEmpty ? ""
                : " Used by \(deleteUsage.count == 1 ? "1 workflow" : "\(deleteUsage.count) workflows"): \(deleteUsage.joined(separator: ", ")). They\u{2019}ll show a problem until you choose another model."
            if pendingDelete.map(ModelLibrary.removesFiles) == false {
                Text("The files stay where they are. You can import them again later." + usage)
            } else {
                Text("The model\u{2019}s files will be moved to the Trash. You can restore them from there until you empty it." + usage)
            }
        }
        .onAppear {
            if viewModel == nil { viewModel = LibraryViewModel(appState: appState) }
            library.reload()
            viewModel?.runQuickChecks()
        }
        .onChange(of: library.models.map(\.id)) { _, _ in viewModel?.runQuickChecks() }
        .task(id: appState.settings.storageDirectory) {
            storage = HardwareInfoService.storageVolume(for: appState.settings.storageDirectory)
        }
        .onChange(of: library.models.count) { _, _ in
            storage = HardwareInfoService.storageVolume(for: appState.settings.storageDirectory)
        }
    }

    // MARK: Summary

    private var summaryBar: some View {
        let library = appState.library
        let count = Label("\(library.models.count) model\(library.models.count == 1 ? "" : "s")", systemImage: "shippingbox")
        let used = Label("\(ByteFormatting.string(UInt64(max(0, library.totalDiskBytes)))) used", systemImage: "internaldrive")
        let folderButton = Button {
            let url = appState.settings.storageDirectory
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            Label("Show Models Folder", systemImage: "folder")
        }
        .buttonStyle(.borderless)
        .help("Show the models folder in Finder")
        // Narrow windows drop the free-space text, then the button's title, never wrapping words.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                count; used
                if let storage {
                    Text("\(ByteFormatting.string(storage.availableBytes)) free on \u{201C}\(storage.volumeName)\u{201D}")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                folderButton
            }
            HStack(spacing: 12) {
                count; used
                Spacer()
                folderButton.labelStyle(.iconOnly)
            }
        }
        .lineLimit(1)
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Table

    private func requestDelete(_ model: InstalledModel) {
        deleteUsage = WorkflowUsage.workflows(using: model.id, in: appState.settings.workflowsDirectory)
        pendingDelete = model
    }

    private func modelTable(_ models: [InstalledModel], profiles: [String: ModelProfile]) -> some View {
        let budget = appState.memoryBudget
        return Table(models, selection: $selection) {
            TableColumn("Model") { model in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(model.descriptor?.name ?? model.id).fontWeight(.medium)
                        if model.availableRevision != nil {
                            Text("Update").font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                        }
                    }
                    Text([model.descriptor.map(sourceLabel), model.descriptor?.author, model.variant?.label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .width(min: 200, ideal: 300)

            TableColumn("Type") { model in
                let profile = profiles[model.id]
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile?.summary ?? (model.architecture == .unknown ? "\u{2014}" : model.architecture.title))
                        .foregroundStyle(.secondary).lineLimit(1)
                    if let status = viewModel?.integrity[model.id], status.isProblem {
                        Label(status.title, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                            .help(status.message)
                    } else if case .single(let role)? = profile?.experts?.layout, profile?.experts?.pairedWith == nil {
                        Label("Partner missing", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .help("Wan 2.2 needs both experts. This file is only the \(role.title) one; its \(role.other.title) partner isn\u{2019}t installed.")
                    } else if profile?.category.isNotUsedYet == true {
                        Text("Not used yet").font(.caption).foregroundStyle(.secondary)
                            .help("ModelForge recognizes this file but nothing uses \(profile?.category.pluralPhrase ?? "it") yet.")
                    }
                }
            }
            .width(min: 140, ideal: 240)

            TableColumn("Memory") { model in
                if let profile = profiles[model.id], profile.category.isNotUsedYet || profile.category.isAddOn {
                    Text("\u{2014}").foregroundStyle(.secondary).help("Not loaded on its own")
                } else if model.kind == .lora {
                    Text("+\(ByteFormatting.string(UInt64(max(0, model.diskBytes))))").monospacedDigit().foregroundStyle(.secondary)
                        .help("Added to the base model\u{2019}s memory when used")
                } else if let estimate = estimate(for: model) {
                    HStack(spacing: 6) {
                        Text(ByteFormatting.estimate(estimate.recommendedBytes)).monospacedDigit()
                        CompatibilityBadge(tier: budget.tier(for: estimate), style: .compact)
                    }
                    .help("\(budget.tier(for: estimate).title) \u{00B7} \(estimate.confidence.title)")
                } else {
                    Text("\u{2014}").foregroundStyle(.secondary)
                }
            }
            .width(min: 90, ideal: 110)

            TableColumn("On Disk") { model in
                Text(ByteFormatting.string(UInt64(max(0, model.diskBytes)))).monospacedDigit()
            }
            .width(min: 70, ideal: 80)

            TableColumn("Last Used") { model in
                Text(model.lastUsedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90)

            TableColumn("Added") { model in
                Text(model.installedAt.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90)
        }
        .contextMenu(forSelectionType: InstalledModel.ID.self) { ids in
            if let id = ids.first, let model = appState.library.model(id: id) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([revealURL(model)]) }
                if let descriptor = model.descriptor, let url = descriptor.webURL, !url.isFileURL {
                    Button(descriptor.source == .civitai ? "Open on Civitai" : descriptor.source == .huggingFace ? "Open on Hugging Face" : "Open Link") {
                        NSWorkspace.shared.open(url)
                    }
                }
                if model.availableRevision != nil {
                    Button("Download Update") { Task { await viewModel?.update(model) } }
                        .disabled(appState.downloads.job(forInstalledID: model.id) != nil)
                }
                Divider()
                Button("Verify Files") { viewModel?.verify(model) }
                Divider()
                Button(ModelLibrary.removesFiles(model) ? "Move to Trash\u{2026}" : "Remove from Library\u{2026}", role: .destructive) { requestDelete(model) }
            }
        } primaryAction: { ids in
            if let id = ids.first, let model = appState.library.model(id: id) {
                NSWorkspace.shared.activateFileViewerSelecting([revealURL(model)])
            }
        }
        .onDeleteCommand {
            if let id = selection, let model = appState.library.model(id: id) { requestDelete(model) }
        }
    }

    private func estimate(for model: InstalledModel) -> MemoryEstimate? {
        guard let variant = model.variant else { return nil }
        let media = model.descriptor?.task?.mediaKind ?? model.architecture.mediaKind
        return MemoryEstimator.estimate(variant: variant, architecture: model.architecture, mediaKind: media,
                                        settings: .defaults(for: model.architecture, mediaKind: media, modelName: model.descriptor?.name))
    }

    private func chooseImport() {
        do {
            importCandidate = try ImportCandidate.choose()
        } catch {
            viewModel?.errorMessage = error.localizedDescription
        }
    }

    private func sourceLabel(_ descriptor: ModelDescriptor) -> String {
        switch descriptor.source {
        case .huggingFace: return ""
        case .civitai: return "Civitai"
        case .url: return "From link"
        case .local:
            if descriptor.tags.contains(TrainingService.trainedTag) {
                let base = descriptor.tags.first { $0.hasPrefix("base:") }.map { " on " + $0.dropFirst(5) } ?? ""
                return "Trained by you" + base
            }
            return descriptor.tags.contains(LocalModelImporter.linkedTag) ? "Linked" : "Imported"
        }
    }

    /// A linked single file reveals the file itself rather than its (shared) folder.
    private func revealURL(_ model: InstalledModel) -> URL {
        if let descriptor = model.descriptor, descriptor.tags.contains(LocalModelImporter.linkedTag), let url = descriptor.webURL { return url }
        return model.folderURL
    }

    private var deleteTitle: String {
        guard let model = pendingDelete else { return "" }
        if !ModelLibrary.removesFiles(model) { return "Remove \u{201C}\(model.descriptor?.name ?? "model")\u{201D} from the Library?" }
        return "Move \u{201C}\(model.descriptor?.name ?? "model")\u{201D} (\(ByteFormatting.string(UInt64(max(0, model.diskBytes))))) to the Trash?"
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }
}

// MARK: - Navigation

/// Lets any screen switch the sidebar selection (e.g. "Browse Models" → Discover).
struct NavigateAction {
    var action: (SidebarItem) -> Void = { _ in }
    func callAsFunction(_ item: SidebarItem) { action(item) }
}

extension EnvironmentValues {
    @Entry var navigate = NavigateAction()
}

// MARK: - Filters

/// What the Library table shows.
enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, models, loras, addOns, attention, unused

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .models: return "Models"
        case .loras: return "LoRAs"
        case .addOns: return "VAEs, Encoders & Other"
        case .attention: return "Needs Attention"
        case .unused: return "Unused for 60 Days"
        }
    }

    func includes(_ model: InstalledModel, profile: ModelProfile?, status: ModelIntegrity.Status?, now: Date = .now) -> Bool {
        let category = profile?.category ?? (model.kind == .lora ? .lora : .checkpoint)
        switch self {
        case .all: return true
        case .models: return category.isBaseModel
        case .loras: return category == .lora
        case .addOns: return !category.isBaseModel && category != .lora
        case .attention: return status?.isProblem == true || (profile?.experts?.pairedWith == nil && {
            if case .single? = profile?.experts?.layout { return true } else { return false } }())
        case .unused: return now.timeIntervalSince(model.lastUsedAt ?? model.installedAt) > 60 * 24 * 3600
        }
    }
}

import AppKit
import SwiftUI

/// Everything generated, with search, filters, details and actions.
struct GalleryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @State private var filter = GalleryFilter()
    @State private var selection = ResultSelection()
    @FocusState private var gridFocused: Bool
    @State private var pendingDelete: [GenerationRecord] = []
    @State private var showInspector = true
    @AppStorage("gallery.tileSize") private var tileSize = 190.0

    var body: some View {
        let gallery = appState.gallery
        let now = Date()
        let visible = gallery.records.filter { filter.matches($0.filterItem, now: now) }

        VStack(spacing: 0) {
            filterBar(models: modelOptions(gallery.records), visibleIDs: visible.map(\.id))
            Divider()
            if gallery.records.isEmpty {
                ContentUnavailableView {
                    Label("Nothing Here Yet", systemImage: "square.grid.2x2")
                } description: {
                    Text("Images, videos and music you generate appear here, with the settings used to make them.")
                } actions: {
                    Button("Create an Image") { navigate(.image) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView {
                    Label("No Results Match", systemImage: "magnifyingglass")
                } description: {
                    Text("Nothing matches this search and these filters.")
                } actions: {
                    Button("Clear Filters") { filter = GalleryFilter() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                grid(visible)
                let selected = selectedRecords(visible)
                if !selected.isEmpty {
                    Divider()
                    ResultSelectionBar(selected: selected, totalCount: visible.count,
                                       selectAll: { selection.selectAll(visible.map(\.id)) },
                                       clear: { selection.clear() },
                                       delete: { pendingDelete = $0 },
                                       singleItemActions: selected.first.flatMap { record in
                                           record.isMissing ? nil : AnyView(Button("Reuse Settings") {
                                               GalleryCommands.reuse(record, appState: appState, navigate: navigate)
                                           })
                                       })
                }
            }
        }
        .navigationTitle("Gallery")
        .searchable(text: $filter.text, placement: .toolbar, prompt: "Search prompts and models")
        .toolbar {
            ToolbarItem {
                Button { showInspector.toggle() } label: { Label("Details", systemImage: "sidebar.right") }
                    .help("Show or hide details")
            }
        }
        .inspector(isPresented: $showInspector) {
            inspector(visible)
                .inspectorColumnWidth(min: 280, ideal: 320, max: 420)
        }
        .onDeleteCommand { pendingDelete = selectedRecords(visible) }
        .trashConfirmation($pendingDelete) { deleted in selection.keepOnly(visible.map(\.id).filter { !deleted.contains($0) }) }
        .onChange(of: visible.map(\.id)) { _, ids in selection.keepOnly(ids) }
    }

    // MARK: Filter bar

    private func filterBar(models: [(id: String, name: String)], visibleIDs: [UUID]) -> some View {
        HStack(spacing: 12) {
            Picker("Type", selection: $filter.kind) {
                Text("All Types").tag(GenerationRecord.Kind?.none)
                Text("Images").tag(Optional(GenerationRecord.Kind.image))
                Text("Videos").tag(Optional(GenerationRecord.Kind.video))
                Text("Music & Audio").tag(Optional(GenerationRecord.Kind.audio))
            }
            .frame(maxWidth: 150)
            Picker("Model", selection: $filter.modelID) {
                Text("All Models").tag(String?.none)
                ForEach(models, id: \.id) { Text($0.name).tag(Optional($0.id)) }
            }
            .frame(maxWidth: 220)
            Picker("Date", selection: $filter.dateRange) {
                ForEach(GalleryFilter.DateRange.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 150)
            Spacer()
            Slider(value: $tileSize, in: 120...320) {
                Text("Thumbnail size")
            } minimumValueLabel: {
                Image(systemName: "square.grid.3x3").accessibilityHidden(true)
            } maximumValueLabel: {
                Image(systemName: "square.grid.2x2").accessibilityHidden(true)
            }
            .frame(width: 140)
            .help("Thumbnail size")
            Text("\(appState.gallery.records.count) items").foregroundStyle(.secondary).font(.callout).monospacedDigit()
            Button("Select All") { selection.selectAll(visibleIDs) }
                .help("Select every item shown (\u{2318}A)")
                .disabled(visibleIDs.isEmpty)
        }
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Grid

    private func grid(_ records: [GenerationRecord]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tileSize, maximum: tileSize * 1.5), spacing: 10)], spacing: 10) {
                ForEach(records) { record in
                    let selected = selection.contains(record.id)
                    tile(record)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(alignment: .topTrailing) {
                            if record.files.count > 1 {
                                Text("\(record.files.count)").font(.caption2.weight(.bold))
                                    .padding(4).background(.regularMaterial, in: Capsule()).padding(6)
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 3))
                        .overlay(alignment: .topLeading) { SelectionCheck(isOn: selected && selection.count > 1) }
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottomLeading) {
                            if record.kind == .video {
                                Image(systemName: "play.fill").font(.caption).foregroundStyle(.white).shadow(radius: 2).padding(8)
                            }
                        }
                        .onTapGesture(count: 2) { if let url = record.primaryFile { NSWorkspace.shared.open(url) } }
                        .onTapGesture { click(record, in: records) }
                        .contextMenu {
                            GalleryActions(records: selected ? selectedRecords(records) : [record]) { pendingDelete = $0 }
                        }
                        .help(record.prompt)
                        .accessibilityLabel("\(record.isMissing ? "Missing file. " : "")\(record.kind == .video ? "Video" : record.kind == .audio ? "Audio" : "Image"): \(record.prompt)")
                        .accessibilityHint("Double-click to open. Use the context menu for more actions.")
                        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            .padding(16)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($gridFocused)
        .resultSelectionCommands(selectAll: { selection.selectAll(records.map(\.id)) }, clear: { selection.clear() })
    }

    @ViewBuilder
    private func tile(_ record: GenerationRecord) -> some View {
        if record.isMissing {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange).accessibilityHidden(true)
                Text("File missing").font(.callout.weight(.medium))
                Text(record.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background.secondary)
        } else if record.kind == .audio {
            VStack(alignment: .leading, spacing: 10) {
                Label(record.modelName, systemImage: "music.note").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                WaveformPlayerView(url: record.primaryFile, compact: true)
                Spacer(minLength: 0)
                Text(record.prompt).font(.callout).lineLimit(3)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background.secondary)
        } else {
            ThumbnailView(url: record.primaryFile, maxPixels: 400)
        }
    }

    /// ⌘-click toggles, ⇧-click extends, plain click selects one.
    private func click(_ record: GenerationRecord, in records: [GenerationRecord]) {
        selection.click(record.id, modifier: ResultSelection.currentModifier, in: records.map(\.id))
        gridFocused = true
    }

    private func selectedRecords(_ records: [GenerationRecord]) -> [GenerationRecord] {
        selection.selected(from: records)
    }

    // MARK: Inspector

    @ViewBuilder
    private func inspector(_ visible: [GenerationRecord]) -> some View {
        let selected = selectedRecords(appState.gallery.records)
        if selected.count == 1, let record = selected.first {
            GalleryDetailView(record: record) { pendingDelete = $0 }
        } else if selected.count > 1 {
            VStack(spacing: 12) {
                Text("\(selected.count) items selected").font(.headline)
                Text("Use the bar below the grid, or right-click, to act on all of them.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No Selection", systemImage: "photo", description: Text("Select an item to see how it was made."))
        }
    }

    private func modelOptions(_ records: [GenerationRecord]) -> [(id: String, name: String)] {
        var seen = Set<String>()
        return records.compactMap { record in
            seen.insert(record.modelID).inserted ? (record.modelID, record.modelName) : nil
        }
    }
}

/// Full metadata for one generation.
struct GalleryDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    let record: GenerationRecord
    var onDelete: ([GenerationRecord]) -> Void

    var body: some View {
        let request = record.imageRequest
        let audio = record.audioRequest
        let video = record.videoRequest
        Form {
            if record.isMissing {
                Section {
                    StatusNotice(text: "The file for this item is missing. It may have been moved, renamed or deleted outside ModelForge.", tone: .caution)
                    Button("Remove Record") { onDelete([record]) }
                }
            }
            Section {
                if record.isMissing {
                    EmptyView()
                } else if record.kind == .audio {
                    ForEach(record.files, id: \.self) { WaveformPlayerView(url: $0, compact: true) }
                } else if record.kind == .video, let url = record.primaryFile {
                    VideoPlayerView(url: url)
                        .aspectRatio(CGFloat(record.videoRequest?.width ?? 16) / CGFloat(max(record.videoRequest?.height ?? 9, 1)), contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    ThumbnailView(url: record.primaryFile, maxPixels: 800, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .onTapGesture(count: 2) { if let url = record.primaryFile { NSWorkspace.shared.open(url) } }
                }
                HStack {
                    Button("Reuse Settings") { GalleryCommands.reuse(record, appState: appState, navigate: navigate) }
                        .buttonStyle(.borderedProminent)
                        .disabled(request == nil && audio == nil && video == nil)
                    if record.kind == .image {
                        Button("Open as Workflow") { GalleryCommands.openAsWorkflow(record, appState: appState, navigate: navigate) }
                            .disabled(!GalleryCommands.canOpenAsWorkflow(record, appState: appState))
                            .help("Make a workflow that makes this picture again, to change it step by step.")
                    }
                    Button("Export\u{2026}") { GalleryCommands.export([record]) }
                    Spacer()
                    Menu {
                        GalleryActions(records: [record], onDelete: onDelete)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            Section {
                Text(record.prompt).textSelection(.enabled)
                if let negative = request?.negativePrompt ?? audio?.negativePrompt ?? video?.negativePrompt, !negative.isEmpty {
                    LabeledContent("Negative") { Text(negative).textSelection(.enabled) }
                }
            } header: {
                HStack {
                    Text("Prompt")
                    Spacer()
                    Button("Copy Prompt") { copy(record.prompt) }.buttonStyle(.borderless).font(.caption)
                    Button("Copy Seed") { copy(String(record.seed)) }.buttonStyle(.borderless).font(.caption)
                }
            }
            Section("Settings") {
                LabeledContent("Model", value: record.modelName)
                if let request {
                    LabeledContent("Size", value: "\(request.width) \u{00D7} \(request.height)")
                    LabeledContent("Steps", value: "\(request.steps)")
                    if let guidance = request.guidance { LabeledContent("Guidance", value: String(format: "%.1f", guidance)) }
                    LabeledContent("Sampler", value: request.scheduler.title)
                    LabeledContent("Seed") { Text(String(record.seed)).monospacedDigit().textSelection(.enabled) }
                    if !request.loras.isEmpty {
                        LabeledContent("LoRAs", value: request.loras.map { "\($0.name) (\(String(format: "%.2f", $0.weight)))" }.joined(separator: ", "))
                    }
                    if let vae = request.vae {
                        LabeledContent("VAE", value: vae.name)
                    }
                    if let embeddings = request.embeddings, !embeddings.isEmpty {
                        LabeledContent("Embeddings", value: embeddings.map { "\($0.name) (\($0.token))" }.joined(separator: ", "))
                    }
                    if let control = request.control {
                        LabeledContent("ControlNet", value: "\(control.name) (\(String(format: "%.2f", control.strength))\(control.detectEdges ? ", edges" : ""))")
                    }
                    if request.initImage != nil {
                        LabeledContent("Start image strength", value: "\(Int(request.strength * 100))%")
                    }
                }
                if let audio {
                    LabeledContent("Duration", value: "\(Int(audio.durationSeconds)) s")
                    LabeledContent("Prompt strength", value: String(format: "%.1f", audio.guidance))
                    if audio.usesSteps { LabeledContent("Steps", value: "\(audio.steps)") }
                    LabeledContent("Format", value: audio.format.rawValue.uppercased())
                    LabeledContent("Seed") { Text(String(record.seed)).monospacedDigit().textSelection(.enabled) }
                    if audio.referenceAudio != nil { LabeledContent("Reference audio", value: "Yes") }
                }
                if let video {
                    LabeledContent("Size", value: "\(video.width) \u{00D7} \(video.height)")
                    LabeledContent("Length", value: "\(video.frames) frames \u{00B7} \(String(format: "%.1f", video.durationSeconds)) s at \(Int(video.fps)) fps")
                    LabeledContent("Steps", value: "\(video.steps)")
                    LabeledContent("Guidance", value: String(format: "%.1f", video.guidance))
                    LabeledContent("Format", value: video.codec == .hevc ? "HEVC" : "H.264")
                    LabeledContent("Seed") { Text(String(record.seed)).monospacedDigit().textSelection(.enabled) }
                    if let image = video.startImage {
                        LabeledContent("Start image") {
                            ThumbnailView(url: image, maxPixels: 160).frame(width: 72, height: 48).clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
            }
            Section("Run") {
                LabeledContent("Created", value: record.createdAt.formatted(date: .abbreviated, time: .shortened))
                if let runID = record.workflowRunID, let run = appState.workflowRuns.runRecord(id: runID) {
                    LabeledContent("Made by workflow") {
                        Button(run.workflowName) {
                            appState.workflowSession.openRunSnapshot(run)
                            navigate(.workflows)
                        }
                        .buttonStyle(.link)
                        .help("Open the workflow as it was when it made this")
                    }
                }
                LabeledContent("Ran on", value: record.target.title)
                LabeledContent("Time", value: String(format: "%.1f s", record.seconds))
                LabeledContent("Peak memory", value: ByteFormatting.string(UInt64(max(0, record.peakMemoryBytes))))
                LabeledContent("Estimated", value: ByteFormatting.estimate(UInt64(max(0, record.estimatedMemoryBytes))))
                if let cents = record.cloudCostCents {
                    LabeledContent("Cloud cost", value: String(format: "$%.2f", Double(cents) / 100))
                }
            }
        }
        .formStyle(.grouped)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension GenerationRecord {
    /// None of its files exist any more (moved or deleted outside the app). Kept and badged
    /// rather than silently removed, so the settings that made it aren't lost.
    var isMissing: Bool { !files.contains { FileManager.default.fileExists(atPath: $0.path) } }
    var existingFiles: [URL] { files.filter { FileManager.default.fileExists(atPath: $0.path) } }
}

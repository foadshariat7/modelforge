import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// An installed model as the inspector offers it.
struct WorkflowModelOption: Identifiable {
    var id: String
    var name: String
    var mediaKind: MediaKind?
    var architecture: ModelArchitecture
    var isLoRA: Bool
    var support: BackendSupport
    var estimate: MemoryEstimate?
    var category: ModelCategory = .checkpoint
    /// LoRAs: the family they fit.
    var baseArchitecture: ModelArchitecture?
    /// "Wan 2.2 · Text to Video · A14B".
    var summary: String = ""
}

/// The right-hand inspector: the workflow when nothing is selected, one node's settings, or
/// actions for several selected nodes. Every control is generated from the node's definition.
struct NodeInspector: View {
    @Bindable var model: WorkflowEditorModel
    let options: [WorkflowModelOption]
    let budget: MemoryBudget
    let check: WorkflowCheckResult?
    /// The run shown on the canvas (this workflow's), if any.
    var run: WorkflowRunController?
    var history: () -> [WorkflowRunRecord] = { [] }
    var recommended: (WorkflowNode) -> [String: Double] = { _ in [:] }
    var openRun: (WorkflowRunRecord) -> Void = { _ in }

    var body: some View {
        Form {
            if let node = model.selectedNode {
                NodeSettings(model: model, node: node, definition: model.definition(of: node), options: options, budget: budget, check: check,
                             run: run, recommended: recommended(node))
                    .id(node.id)
            } else if model.selection.count > 1 {
                MultipleSelection(model: model)
            } else {
                WorkflowOverview(model: model, check: check, history: history, openRun: openRun, isRunning: run?.isRunning ?? false)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

// MARK: - Workflow (nothing selected)

private struct WorkflowOverview: View {
    @Bindable var model: WorkflowEditorModel
    let check: WorkflowCheckResult?
    let history: () -> [WorkflowRunRecord]
    let openRun: (WorkflowRunRecord) -> Void
    let isRunning: Bool

    var body: some View {
        Section("Workflow") {
            CommitTextField(label: "Name", text: model.document.name) { model.rename($0) }
            LabeledContent("Nodes", value: "\(model.document.nodes.count)")
            LabeledContent("Connections", value: "\(model.document.edges.count)")
            CommitTextEditor(label: "Notes", text: model.document.metadata.notes, placeholder: "What this workflow is for") { model.setNotes($0) }
        }
        IssueList(model: model, issues: model.report.issues, title: "Problems")
        RunHistory(runs: history(), openRun: openRun)
        if model.document.nodes.isEmpty {
            Section {
                Text("Add a node with the + button or press Space. Drag from a port to another to connect them.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Several selected

private struct MultipleSelection: View {
    @Bindable var model: WorkflowEditorModel

    var body: some View {
        Section("\(model.selection.count) nodes selected") {
            Menu("Align") {
                Button("Left Edges") { model.align(.left) }
                Button("Right Edges") { model.align(.right) }
                Button("Top Edges") { model.align(.top) }
                Button("Bottom Edges") { model.align(.bottom) }
                Button("Horizontal Centers") { model.align(.centerY) }
                Button("Vertical Centers") { model.align(.centerX) }
                Divider()
                Button("Distribute Horizontally") { model.align(.distributeX) }
                Button("Distribute Vertically") { model.align(.distributeY) }
            }
            Button("Group") { model.groupSelection() }
            Button("Duplicate") { model.duplicateSelection() }
            Button("Delete", role: .destructive) { model.deleteSelection() }
        }
        IssueList(model: model, issues: model.report.issues.filter { $0.node.map(model.selection.contains) ?? false }, title: "Problems")
    }
}

// MARK: - One node

private struct NodeSettings: View {
    @Bindable var model: WorkflowEditorModel
    let node: WorkflowNode
    let definition: NodeDefinition?
    let options: [WorkflowModelOption]
    let budget: MemoryBudget
    let check: WorkflowCheckResult?
    let run: WorkflowRunController?
    /// The model's values for settings left unchanged.
    let recommended: [String: Double]

    var body: some View {
        if let definition {
            Section {
                Text(definition.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                CommitTextField(label: "Name on canvas", text: node.title ?? "", placeholder: definition.displayName) {
                    model.setTitle($0, of: node.id)
                }
            } header: {
                Label(definition.displayName, systemImage: PortStyle.symbol(definition.category))
            }

            if !definition.parameters.isEmpty {
                Section("Settings") {
                    ForEach(definition.parameters, id: \.id) { parameter in
                        ParameterEditor(model: model, node: node, parameter: parameter, options: options, budget: budget,
                                        recommended: recommended[parameter.id])
                    }
                }
            }

            if !definition.inputs.isEmpty {
                Section("Inputs") {
                    ForEach(definition.inputs, id: \.id) { input in
                        let edge = model.document.incoming(node.id).first { $0.to.port == input.id }
                        let source = edge.flatMap { model.document.node($0.from.node) }
                        LabeledContent {
                            if let source {
                                Button(source.title ?? model.definition(of: source)?.displayName ?? "Node") {
                                    model.selection = [source.id]
                                }
                                .buttonStyle(.link)
                                .help("Select the connected node")
                            } else {
                                Text(input.isOptional ? "Not connected (optional)" : "Not connected")
                                    .foregroundStyle(input.isOptional ? Color.secondary : Color.red)
                            }
                        } label: {
                            Label {
                                Text(input.name)
                            } icon: {
                                PortDot(type: input.type, connected: source != nil)
                            }
                        }
                        if let help = input.help { Text(help).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }

            if let run, let live = run.nodes[node.id], live.status != .pending {
                LastRunSection(live: live, seed: run.seeds[node.id])
            } else if let check, let values = checkedValues(check), !values.isEmpty {
                Section("Last check") {
                    ForEach(values, id: \.0) { name, text in LabeledContent(name, value: text) }
                }
            } else if let check, check.engineSteps.contains(node.id) {
                Section("Last check") {
                    StatusNotice(text: "Needs a model: runs when you press Run.", tone: .info)
                }
            }

            IssueList(model: model, issues: model.issues(for: node.id), title: "Problems")
        } else {
            Section {
                StatusNotice(text: "\u{201C}\(node.type)\u{201D} isn\u{2019}t a node this version of ModelForge knows. It may come from a newer version or a plugin that isn\u{2019}t installed.", tone: .caution)
                Button("Delete Node", role: .destructive) { model.deleteSelection() }
            }
        }
    }

    private func checkedValues(_ check: WorkflowCheckResult) -> [(String, String)]? {
        guard let definition else { return nil }
        return definition.outputs.compactMap { output in
            guard let value = check.values[PortRef(node: node.id, port: output.id)] else { return nil }
            switch value {
            case .string(let text): return (output.name, "\u{201C}\(text)\u{201D}")
            case .number(let number): return (output.name, number.rounded() == number ? String(Int(number)) : String(number))
            case .bool(let on): return (output.name, on ? "Yes" : "No")
            case .media(let urls, _): return (output.name, urls.map(\.lastPathComponent).joined(separator: ", "))
            case .handle: return nil
            }
        }
    }
}

/// A node's state and result in the run shown on the canvas.
private struct LastRunSection: View {
    let live: WorkflowRunController.NodeLive
    let seed: UInt32?

    var body: some View {
        Section("Last run") {
            switch live.status {
            case .running: StatusNotice(text: live.detail ?? "Running\u{2026}", tone: .info)
            case .succeeded:
                if let start = live.startedAt, let end = live.finishedAt {
                    LabeledContent("Done in", value: String(format: "%.1f s", end.timeIntervalSince(start)))
                } else {
                    StatusNotice(text: "Done", tone: .success)
                }
            case .failed(let message): StatusNotice(text: message, tone: .failure)
            case .cancelled: StatusNotice(text: "Stopped before it finished.", tone: .info)
            case .skipped: StatusNotice(text: "Not run: it doesn\u{2019}t lead to an output.", tone: .info)
            case .pending: EmptyView()
            }
            if let seed {
                LabeledContent("Seed used") { Text(String(seed)).monospacedDigit().textSelection(.enabled) }
            }
            ForEach(live.files, id: \.self) { file in
                HStack {
                    ThumbnailView(url: file, maxPixels: 200).frame(width: 48, height: 36).clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(file.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(file.lastPathComponent) in Finder")
                }
            }
        }
    }
}

/// Recent runs of the workflow, newest first.
private struct RunHistory: View {
    let runs: [WorkflowRunRecord]
    let openRun: (WorkflowRunRecord) -> Void

    var body: some View {
        if !runs.isEmpty {
            Section("Runs") {
                ForEach(runs, id: \.id) { run in
                    HStack {
                        Image(systemName: symbol(run.outcome)).foregroundStyle(color(run.outcome)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                            Text(detail(run)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Menu {
                            Button("Open This Version") { openRun(run) }
                            Button("Copy Log") { copyLog(run) }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Actions for the run of \(run.startedAt.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
            }
        }
    }

    private func symbol(_ outcome: WorkflowRunRecord.Outcome) -> String {
        switch outcome {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle"
        case .running: return "circle.dotted"
        }
    }

    private func color(_ outcome: WorkflowRunRecord.Outcome) -> Color {
        switch outcome {
        case .succeeded: return .green
        case .failed: return .red
        default: return .secondary
        }
    }

    private func detail(_ run: WorkflowRunRecord) -> String {
        var parts: [String] = []
        switch run.outcome {
        case .succeeded: parts.append(run.savedRecordIDs.isEmpty ? "Finished" : "\(run.savedRecordIDs.count) saved")
        case .cancelled: parts.append("Stopped")
        case .failed: parts.append(run.message ?? "Failed")
        case .running: parts.append("Running or interrupted")
        }
        if let end = run.finishedAt { parts.append(String(format: "%.0f s", end.timeIntervalSince(run.startedAt))) }
        if run.workflowRevision > 0 { parts.append("revision \(run.workflowRevision)") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func copyLog(_ run: WorkflowRunRecord) {
        let titles = Dictionary(run.nodes.map { ($0.node, $0.title) }, uniquingKeysWith: { a, _ in a })
        let text = (["\(run.workflowName), run of \(run.startedAt.formatted())"] + run.log.map { $0.formatted(titles: titles) })
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Problems for a node or the workflow; clicking one selects the node it concerns.
private struct IssueList: View {
    @Bindable var model: WorkflowEditorModel
    let issues: [ValidationIssue]
    let title: String

    var body: some View {
        if !issues.isEmpty {
            Section(title) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    Button {
                        if let node = issue.node { model.selection = [node] }
                    } label: {
                        StatusNotice(text: issue.message, tone: issue.severity == .error ? .failure : .caution)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(issue.node == nil)
                }
            }
        }
    }
}

// MARK: - Parameter editors

/// One setting, with an editor chosen by its kind. Text and numbers commit on Return or when the
/// field loses focus, so typing is one undo step and partial input is never rewritten.
private struct ParameterEditor: View {
    @Bindable var model: WorkflowEditorModel
    let node: WorkflowNode
    let parameter: ParameterDefinition
    let options: [WorkflowModelOption]
    let budget: MemoryBudget
    /// For settings the model tunes: its recommended value, used while the setting is unchanged.
    var recommended: Double?
    @State private var showingImporter = false
    @State private var showAllLoRAs = false

    /// For Apply LoRA: the family of the model it's applied to.
    private var upstreamFamily: ModelArchitecture? {
        guard let source = WorkflowValidator.modelSource(for: node.id, in: model.document, registry: model.registry),
              let id = source.loader.parameters["model"]?.stringValue else { return nil }
        return options.first { $0.id == id }?.architecture
    }

    private var isUnchanged: Bool { node.parameters[parameter.id] == nil }
    private var value: ParameterValue? {
        if isUnchanged, let recommended { return .number(recommended) }
        return node.parameters[parameter.id] ?? parameter.defaultValue
    }
    private func set(_ value: ParameterValue?) { model.setParameter(parameter.id, of: node.id, to: value) }

    var body: some View {
        Group {
            switch parameter.kind {
            case .text(let multiline):
                if multiline {
                    CommitTextEditor(label: parameter.name, text: value?.stringValue ?? "", placeholder: "") { set(.string($0)) }
                } else {
                    CommitTextField(label: parameter.name, text: value?.stringValue ?? "") { set(.string($0)) }
                }
            case .number(let min, let max, let step, let integer):
                NumberEditor(label: parameter.name, value: value?.numberValue, min: min, max: max, step: step, integer: integer) { set(.number($0)) }
            case .toggle:
                Toggle(parameter.name, isOn: Binding(get: { value?.boolValue ?? false }, set: { set(.bool($0)) }))
            case .choice(let choices):
                Picker(parameter.name, selection: Binding(get: { value?.stringValue ?? choices.first ?? "" }, set: { set(.string($0)) })) {
                    ForEach(choices, id: \.self) { Text($0.first?.isUppercase == true ? $0 : $0.capitalized).tag($0) }
                }
            case .seed:
                SeedEditor(value: value?.numberValue) { set($0.map { .number(Double($0)) }) }
            case .asset(let kind):
                assetEditor(kind)
            case .model(let media, let lora):
                modelEditor(media: media, lora: lora)
            case .component(let category):
                componentEditor(category)
            }
        }
        if let help = parameter.help { Text(help).font(.caption).foregroundStyle(.secondary) }
        if let recommended {
            if isUnchanged {
                Text("Recommended for this model.").font(.caption).foregroundStyle(.secondary)
            } else if node.parameters[parameter.id]?.numberValue != recommended {
                Button("Use Recommended (\(recommended.rounded() == recommended ? String(Int(recommended)) : String(format: "%.1f", recommended)))") {
                    set(nil)
                }
                .buttonStyle(.link).font(.caption)
            }
        }
        ForEach(model.issues(for: node.id).filter { $0.port == parameter.id }, id: \.message) { issue in
            StatusNotice(text: issue.message, tone: .failure).font(.caption)
        }
    }

    @ViewBuilder
    private func assetEditor(_ kind: AssetReference.Kind) -> some View {
        LabeledContent(parameter.name) {
            HStack {
                if let asset = value?.assetValue {
                    Text(URL(fileURLWithPath: asset.path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button("Replace\u{2026}") { showingImporter = true }.buttonStyle(.borderless)
                } else {
                    Button("Choose\u{2026}") { showingImporter = true }
                }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [kind == .image ? .image : kind == .video ? .movie : kind == .audio ? .audio : .item]) { result in
            if case .success(let url) = result {
                let folder = model.fileURL?.deletingLastPathComponent()
                var path = url.path
                if let folder, path.hasPrefix(folder.path + "/") { path = String(path.dropFirst(folder.path.count + 1)) }
                set(.asset(AssetReference(kind: kind, path: path)))
            }
        }
    }

    @ViewBuilder
    private func modelEditor(media: MediaKind?, lora: Bool) -> some View {
        // LoRAs: only those that fit the model they're applied to, unless "Show All LoRAs" is on.
        let family = lora ? upstreamFamily : nil
        let all = options.filter { $0.isLoRA == lora && (lora || $0.category.isBaseModel) && (media == nil || $0.mediaKind == media || lora) }
        let candidates = all.filter { option in
            guard lora, !showAllLoRAs, let family, family != .unknown else { return true }
            let base = option.baseArchitecture ?? option.architecture
            return base == .unknown || base == family || option.id == value?.stringValue
        }
        let selected = value?.stringValue
        Picker(parameter.name, selection: Binding(get: { selected ?? "" }, set: { set($0.isEmpty ? nil : .string($0)) })) {
            Text(lora ? "Choose a LoRA" : "Choose a model").tag("")
            ForEach(MediaKind.allCases, id: \.self) { kind in
                let group = candidates.filter { $0.mediaKind == kind }
                if !group.isEmpty {
                    Section(kind.rawValue.capitalized) {
                        ForEach(group) { option in Text(option.name).tag(option.id) }
                    }
                }
            }
            if let selected, !selected.isEmpty, !candidates.contains(where: { $0.id == selected }) {
                Text("\(selected) (not installed)").tag(selected)
            }
        }
        if candidates.isEmpty {
            Text(lora ? (all.isEmpty ? "No LoRAs are installed. Find them in Discover." : "None of your LoRAs is made for \(family?.title ?? "this model").")
                 : "No models are installed. Find them in Discover.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if lora, let family, family != .unknown, all.count != candidates.count || showAllLoRAs {
            Toggle("Show LoRAs for other families", isOn: $showAllLoRAs).font(.caption)
            if !showAllLoRAs {
                Text("Showing LoRAs made for \(family.title).").font(.caption).foregroundStyle(.secondary)
            }
        }
        if let option = candidates.first(where: { $0.id == selected }), !option.summary.isEmpty {
            Text(option.summary).font(.caption).foregroundStyle(.secondary)
        }
        if let option = candidates.first(where: { $0.id == selected }), !option.isLoRA {
            ModelFacts(support: option.support, estimate: option.estimate, budget: budget, suggestion: nil,
                       tier: option.estimate.map(budget.tier(for:)))
        }
    }
}

extension ParameterEditor {
    /// Load VAE and Load Embedding: installed add-ons of one category. Embeddings are filtered to
    /// the family of the model whose text encoder they extend.
    @ViewBuilder
    func componentEditor(_ category: ModelCategory) -> some View {
        let family: ModelArchitecture? = category == .embedding
            ? WorkflowValidator.loader(feeding: node.id, port: "textEncoder", in: model.document)
                .flatMap { loader in options.first { $0.id == loader.parameters["model"]?.stringValue }?.architecture }
            : nil
        let all = options.filter { $0.category == category }
        let candidates = all.filter { option in
            guard let family, family != .unknown, let base = option.baseArchitecture, base != .unknown else { return true }
            return base == family || option.id == value?.stringValue
        }
        let selected = value?.stringValue
        Picker(parameter.name, selection: Binding(get: { selected ?? "" }, set: { set($0.isEmpty ? nil : .string($0)) })) {
            Text("Choose \(category.phrase)").tag("")
            ForEach(candidates) { option in Text(option.name).tag(option.id) }
            if let selected, !selected.isEmpty, !all.contains(where: { $0.id == selected }) {
                Text("\(selected) (not installed)").tag(selected)
            }
        }
        if candidates.isEmpty {
            Text(all.isEmpty ? "No \(category.pluralPhrase) are installed. Find them in Discover, or link a folder that has them."
                 : "None of your \(category.pluralPhrase) is made for \(family?.title ?? "this model").")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let option = all.first(where: { $0.id == selected }), !option.summary.isEmpty {
            Text(option.summary).font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension MediaKind: CaseIterable {
    public static var allCases: [MediaKind] { [.image, .video, .audio] }
}

/// A text field that commits on Return or when it loses focus (not on every keystroke).
struct CommitTextField: View {
    let label: String
    let text: String
    var placeholder: String = ""
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $draft, prompt: placeholder.isEmpty ? nil : Text(placeholder))
            .focused($focused)
            .onAppear { draft = text }
            .onChange(of: text) { _, new in if !focused { draft = new } }
            .onSubmit { if draft != text { commit(draft) } }
            .onChange(of: focused) { _, isFocused in if !isFocused, draft != text { commit(draft) } }
            .onDisappear { if draft != text { commit(draft) } }
    }
}

/// A multiline editor that commits when it loses focus or disappears.
struct CommitTextEditor: View {
    let label: String
    let text: String
    let placeholder: String
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $draft)
                    .focused($focused)
                    .font(.body)
                    .frame(minHeight: 80, maxHeight: 180)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(label)
                if draft.isEmpty && !placeholder.isEmpty {
                    Text(placeholder).foregroundStyle(.tertiary).padding(.horizontal, 5).allowsHitTesting(false)
                }
            }
        }
        .onAppear { draft = text }
        .onChange(of: text) { _, new in if !focused { draft = new } }
        .onChange(of: focused) { _, isFocused in if !isFocused, draft != text { commit(draft) } }
        .onDisappear { if draft != text { commit(draft) } }
    }
}

/// A number field (plus a slider when bounded). Typed text is checked when committed; invalid
/// input shows a message next to the field instead of being changed.
struct NumberEditor: View {
    let label: String
    let value: Double?
    let min: Double?
    let max: Double?
    let step: Double?
    let integer: Bool
    let commit: (Double) -> Void
    @State private var draft = ""
    @State private var problem: String?
    @State private var sliderValue = 0.0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(label) {
                HStack(spacing: 6) {
                    if let min, let max {
                        Slider(value: $sliderValue, in: min...max, step: step ?? (integer ? 1 : (max - min) / 100)) { editing in
                            if !editing { commit(integer ? sliderValue.rounded() : sliderValue) }
                        }
                        .labelsHidden()
                        .frame(minWidth: 80)
                        .accessibilityLabel(label)
                    }
                    TextField(label, text: $draft)
                        .labelsHidden()
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($focused)
                        .onSubmit(apply)
                }
            }
            if let problem { StatusNotice(text: problem, tone: .failure).font(.caption) }
        }
        .onAppear(perform: sync)
        .onChange(of: value) { _, _ in if !focused { sync() } }
        .onChange(of: sliderValue) { _, new in if !focused { draft = format(new) } }
        .onChange(of: focused) { _, isFocused in if !isFocused { apply() } }
    }

    private func sync() {
        draft = value.map(format) ?? ""
        sliderValue = value ?? min ?? 0
        problem = nil
    }

    private func apply() {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        guard let number = Double(trimmed) else {
            problem = trimmed.isEmpty ? "Enter a number." : "\u{201C}\(trimmed)\u{201D} isn\u{2019}t a number."
            return
        }
        if integer && number.rounded() != number { problem = "Use a whole number."; return }
        if let min, number < min { problem = "Use \(format(min)) or more."; return }
        if let max, number > max { problem = "Use \(format(max)) or less."; return }
        problem = nil
        if number != value { commit(number) }
    }

    private func format(_ number: Double) -> String {
        number.rounded() == number ? String(Int(number)) : String(format: "%g", number)
    }
}

/// A seed: random each run, or a fixed whole number (validated like the workspaces' seed field).
private struct SeedEditor: View {
    let value: Double?
    let commit: (UInt32?) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        Toggle("Random seed each run", isOn: Binding(get: { value == nil }, set: { random in
            commit(random ? nil : UInt32(text) ?? UInt32.random(in: 0...UInt32.max))
        }))
        if value != nil {
            LabeledContent("Seed") {
                TextField("Seed", text: $text).labelsHidden().frame(width: 110).monospacedDigit()
                    .focused($focused)
                    .onSubmit(apply)
            }
            if let error = SeedInput.error(text, random: false) {
                StatusNotice(text: error, tone: .failure).font(.caption)
            }
        }
        EmptyView()
            .onAppear { text = value.map { String(UInt32($0)) } ?? "" }
            .onChange(of: value) { _, new in if !focused { text = new.map { String(UInt32($0)) } ?? "" } }
            .onChange(of: focused) { _, isFocused in if !isFocused { apply() } }
    }

    private func apply() {
        if let seed = SeedInput.value(text, random: false), Double(seed) != value { commit(seed) }
    }
}

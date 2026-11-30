import AppKit
import SwiftUI

/// Port colors and shapes. Shape tells light values, media and engine objects apart, so a port's
/// kind never depends on color alone.
enum PortStyle {
    static func color(_ type: PortType) -> Color {
        switch type {
        case .string: return .green
        case .number: return .blue
        case .boolean: return .gray
        case .image: return .purple
        case .video: return .pink
        case .audio: return .orange
        case .file: return .brown
        case .model: return .indigo
        case .textEncoder: return .teal
        case .vae: return .red
        case .lora: return .mint
        case .conditioning: return .yellow
        case .latent: return .cyan
        }
    }

    enum Shape { case circle, square, diamond }

    static func shape(_ type: PortType) -> Shape {
        if type.isEngineHandle { return .diamond }
        switch type {
        case .image, .video, .audio, .file: return .square
        default: return .circle
        }
    }

    static func symbol(_ category: NodeCategory) -> String {
        switch category {
        case .input: return "text.cursor"
        case .model: return "cube"
        case .processing: return "slider.horizontal.3"
        case .generation: return "sparkles"
        case .output: return "square.and.arrow.down"
        case .utility: return "function"
        }
    }
}

/// A port's dot, in its type's color and shape.
struct PortDot: View {
    let type: PortType
    var connected: Bool
    var highlighted = false
    var dimmed = false

    var body: some View {
        let color = PortStyle.color(type)
        Group {
            switch PortStyle.shape(type) {
            case .circle: Circle().fill(connected ? color : StudioTheme.panel).overlay(Circle().stroke(color, lineWidth: 2))
            case .square: RoundedRectangle(cornerRadius: 2).fill(connected ? color : StudioTheme.panel)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(color, lineWidth: 2))
            case .diamond: Rectangle().fill(connected ? color : StudioTheme.panel)
                .overlay(Rectangle().stroke(color, lineWidth: 2)).rotationEffect(.degrees(45)).scaleEffect(0.8)
            }
        }
        .frame(width: 10, height: 10)
        .scaleEffect(highlighted ? 1.5 : 1)
        .opacity(dimmed ? 0.25 : 1)
    }
}

/// What a run shows on a node: its state, progress, and the result it produced.
struct NodeRunDisplay: Equatable {
    var status: NodeRunStatus
    var fraction: Double?
    var detail: String?
    var preview: Data?
    var files: [URL] = []
    var fileType: PortType?
}

/// One node on the canvas, drawn from its definition at canvas scale (the canvas zooms the layer).
struct NodeView: View {
    let node: WorkflowNode
    let definition: NodeDefinition?
    let isSelected: Bool
    let issues: [ValidationIssue]
    let connectedPorts: Set<String>
    /// While a connection is being dragged: ports that would accept it and ports that wouldn't.
    var acceptingPorts: Set<String> = []
    var refusingPorts: Set<String> = []
    var stepNumber: Int?
    var summary: String
    var run: NodeRunDisplay?

    var body: some View {
        let hasError = issues.contains { $0.severity == .error }
        let failed = run.map { if case .failed = $0.status { return true } else { return false } } ?? false
        let running = run?.status == .running
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                header(hasError: hasError)
                Divider()
                ports
                HStack(spacing: 8) {
                    Text(footerText.isEmpty ? " " : footerText)
                        .font(.caption).foregroundStyle(failed ? Color.red : .secondary).lineLimit(1).truncationMode(.middle)
                    if running {
                        Spacer(minLength: 0)
                        ProgressView(value: run?.fraction ?? 0).progressViewStyle(.linear).controlSize(.small)
                            .frame(width: 90)
                            .opacity(run?.fraction == nil ? 0.3 : 1)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: CanvasGeometry.summaryHeight)
            }
            .frame(width: CanvasGeometry.nodeWidth, alignment: .topLeading)
            .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: StudioTokens.controlRadius + 2))
            .overlay(RoundedRectangle(cornerRadius: StudioTokens.controlRadius + 2)
                .stroke(hasError || failed ? Color.red : running || isSelected ? Color.accentColor : Color.primary.opacity(0.15),
                        lineWidth: isSelected || hasError || failed || running ? 2 : 1))
            result
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(hasError: hasError))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var footerText: String {
        guard let run else { return summary }
        switch run.status {
        case .running: return run.detail ?? "Running\u{2026}"
        case .failed(let message): return message
        default: return summary
        }
    }

    /// The live preview while running, then the result (pictures as thumbnails, other files by name).
    @ViewBuilder
    private var result: some View {
        if let run {
            if run.status == .running, let data = run.preview, let image = NSImage(data: data) {
                // Fixed size: the canvas lays nodes out in a 1×1 frame, so a flexible image would collapse.
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: CanvasGeometry.nodeWidth, height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else if !run.files.isEmpty {
                if run.fileType == .image {
                    HStack(spacing: 4) {
                        ForEach(run.files.prefix(4), id: \.self) { file in
                            ThumbnailView(url: file, maxPixels: 280, contentMode: .fit)
                                .frame(width: run.files.count == 1 ? CanvasGeometry.nodeWidth : (CanvasGeometry.nodeWidth - 12) / 4,
                                       height: run.files.count == 1 ? 140 : 52)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                } else {
                    Label(run.files.count == 1 ? run.files[0].lastPathComponent : "\(run.files.count) files",
                          systemImage: run.fileType == .video ? "film" : run.fileType == .audio ? "waveform" : "doc")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .frame(width: CanvasGeometry.nodeWidth, alignment: .leading)
                }
            }
        }
    }

    private func header(hasError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: definition.map { PortStyle.symbol($0.category) } ?? "questionmark.square.dashed")
                .foregroundStyle(.secondary).font(.caption)
            Text(node.title ?? definition?.displayName ?? node.type.rawValue)
                .font(.callout.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 2)
            if let run, run.status != .pending {
                runBadge(run.status)
            } else if let stepNumber {
                Text("\(stepNumber)").font(.caption2.weight(.bold)).monospacedDigit()
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.accentColor.opacity(run == nil ? 0.18 : 0.08), in: Capsule())
                    .foregroundStyle(run == nil ? .primary : .secondary)
                    .help(run == nil ? "Runs as step \(stepNumber)" : "Waiting: step \(stepNumber)")
            }
            if hasError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                    .help(issues.first { $0.severity == .error }?.message ?? "")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: CanvasGeometry.headerHeight)
    }

    @ViewBuilder
    private func runBadge(_ status: NodeRunStatus) -> some View {
        switch status {
        case .running:
            Image(systemName: "circle.dotted").foregroundStyle(Color.accentColor).font(.caption).help("Running")
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption).help("Done")
        case .failed(let message):
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).font(.caption).help(message)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary).font(.caption).help("Stopped")
        case .skipped:
            Image(systemName: "minus.circle").foregroundStyle(.secondary).font(.caption).help("Not run: doesn\u{2019}t lead to an output")
        case .pending:
            EmptyView()
        }
    }

    private var ports: some View {
        let inputs = definition?.inputs ?? []
        let outputs = definition?.outputs ?? []
        return VStack(spacing: 0) {
            ForEach(0..<max(inputs.count, outputs.count), id: \.self) { row in
                HStack(spacing: 6) {
                    if row < inputs.count {
                        let port = inputs[row]
                        PortDot(type: port.type, connected: connectedPorts.contains("in:" + port.id),
                                highlighted: acceptingPorts.contains("in:" + port.id), dimmed: refusingPorts.contains("in:" + port.id))
                            .offset(x: -5)
                        Text(port.name + (port.isOptional ? "" : ""))
                            .font(.caption).foregroundStyle(port.isOptional ? .secondary : .primary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if row < outputs.count {
                        let port = outputs[row]
                        Text(port.name).font(.caption).lineLimit(1)
                        PortDot(type: port.type, connected: connectedPorts.contains("out:" + port.id),
                                highlighted: acceptingPorts.contains("out:" + port.id), dimmed: refusingPorts.contains("out:" + port.id))
                            .offset(x: 5)
                    }
                }
                .frame(height: CanvasGeometry.portRowHeight)
            }
        }
    }

    private func accessibilityText(hasError: Bool) -> String {
        var parts = [node.title ?? definition?.displayName ?? node.type.rawValue]
        if let definition { parts.append(definition.category.title) }
        if !summary.isEmpty { parts.append(summary) }
        if hasError, let issue = issues.first(where: { $0.severity == .error }) { parts.append("Problem: \(issue.message)") }
        if let run {
            switch run.status {
            case .running: parts.append("Running" + (run.detail.map { ", \($0)" } ?? ""))
            case .succeeded: parts.append("Done")
            case .failed(let message): parts.append("Failed: \(message)")
            case .cancelled: parts.append("Stopped")
            case .skipped: parts.append("Not run")
            case .pending: break
            }
        }
        return parts.joined(separator: ", ")
    }
}

/// A short line of a node's key settings, e.g. "1024 × 1024 · 25 steps".
enum NodeSummary {
    @MainActor
    static func text(for node: WorkflowNode, definition: NodeDefinition?, modelName: (String) -> String?) -> String {
        guard let definition else { return "Unknown node type" }
        func value(_ id: String) -> ParameterValue? { node.parameters[id] ?? definition.parameter(id)?.defaultValue }
        func number(_ id: String) -> String? { value(id)?.numberValue.map { $0.rounded() == $0 ? String(Int($0)) : String(format: "%.2g", $0) } }
        switch definition.id {
        case BuiltInNodes.prompt:
            let text = value("text")?.stringValue ?? ""
            return text.isEmpty ? "Empty" : "\u{201C}\(text)\u{201D}"
        case BuiltInNodes.loadModel:
            guard let id = value("model")?.stringValue, !id.isEmpty else { return "No model chosen" }
            return modelName(id) ?? id
        case BuiltInNodes.applyLoRA:
            guard let id = value("lora")?.stringValue, !id.isEmpty else { return "No LoRA chosen" }
            return "\(modelName(id) ?? id) \u{00B7} \(number("weight") ?? "1")"
        case BuiltInNodes.loadImage, BuiltInNodes.loadVideo, BuiltInNodes.loadAudio:
            return value("file")?.assetValue.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? "No file chosen"
        case BuiltInNodes.seed:
            return number("seed").map { "Seed \($0)" } ?? "Random each run"
        case ImageNodes.sample:
            // Unchanged steps and guidance follow the model's recommendations.
            var parts: [String] = []
            if let steps = node.parameters["steps"]?.numberValue { parts.append("\(Int(steps)) steps") }
            if let denoise = value("denoise")?.numberValue, denoise < 1 { parts.append("denoise \(String(format: "%.2g", denoise))") }
            return parts.isEmpty ? "Model\u{2019}s recommended settings" : parts.joined(separator: " \u{00B7} ")
        case ImageNodes.loadVAE, ImageNodes.loadEmbedding, ImageNodes.applyControlNet:
            let key = definition.id == ImageNodes.loadVAE ? "vae" : definition.id == ImageNodes.loadEmbedding ? "embedding" : "controlnet"
            guard let id = value(key)?.stringValue, !id.isEmpty else { return "Nothing chosen" }
            return modelName(id) ?? id
        case _ where WorkflowRequestBuilder.generationTypes.contains(definition.id):
            // Unchanged settings follow the model's recommendations, so only changed ones are listed.
            func set(_ id: String) -> String? { node.parameters[id]?.numberValue.map { $0.rounded() == $0 ? String(Int($0)) : String(format: "%.2g", $0) } }
            var parts: [String] = []
            if let width = set("width"), let height = set("height") { parts.append("\(width) \u{00D7} \(height)") }
            if let frames = set("frames") { parts.append("\(frames) frames") }
            if let duration = set("duration") { parts.append("\(duration) s") }
            if let steps = set("steps") { parts.append("\(steps) steps") }
            if let count = set("count"), count != "1" { parts.append("\(count) images") }
            return parts.isEmpty ? "Model\u{2019}s recommended settings" : parts.joined(separator: " \u{00B7} ")
        default:
            var parts: [String] = []
            if let width = number("width"), let height = number("height") { parts.append("\(width) \u{00D7} \(height)") }
            if let frames = number("frames") { parts.append("\(frames) frames") }
            if let duration = number("duration") { parts.append("\(duration) s") }
            if let steps = number("steps") { parts.append("\(steps) steps") }
            if parts.isEmpty, let first = definition.parameters.first, let shown = value(first.id) {
                switch shown {
                case .string(let text): parts.append(text)
                case .number: parts.append("\(first.name) \(number(first.id) ?? "")")
                case .bool(let on): parts.append("\(first.name): \(on ? "on" : "off")")
                default: break
                }
            }
            return parts.joined(separator: " \u{00B7} ")
        }
    }
}

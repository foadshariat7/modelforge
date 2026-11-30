import SwiftUI

/// A connection dropped on empty canvas: the palette offers only nodes that can take it, and the
/// new node is connected to it.
struct PendingConnection: Equatable {
    var from: PortRef
    /// The dragged end was an input (so the new node must offer a matching output).
    var fromInput: Bool
    var type: PortType
    var at: CanvasPoint
}

/// Add-node search: every registered node grouped by category, with its summary.
struct NodePalette: View {
    let registry: NodeRegistry
    var pending: PendingConnection?
    let choose: (NodeDefinition) -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var matches: [NodeDefinition] {
        registry.definitions.values
            .filter { definition in
                guard let pending else { return true }
                let ports = pending.fromInput ? definition.outputs : definition.inputs
                return ports.contains { pending.fromInput ? $0.type.canConnect(to: pending.type) : pending.type.canConnect(to: $0.type) }
            }
            .filter { definition in
                let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
                return needle.isEmpty || definition.displayName.lowercased().contains(needle)
                    || definition.summary.lowercased().contains(needle) || definition.category.title.lowercased().contains(needle)
            }
            .sorted { $0.displayName < $1.displayName }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search nodes", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if let first = matches.first { choose(first) } }
                .padding(StudioTokens.Space.s)
            if let pending {
                Text("Nodes that accept \(pending.type.title)").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, StudioTokens.Space.s)
            }
            List {
                ForEach(NodeCategory.allCases, id: \.self) { category in
                    let items = matches.filter { $0.category == category }
                    if !items.isEmpty {
                        Section(category.title) {
                            ForEach(items) { definition in
                                Button { choose(definition) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Label(definition.displayName, systemImage: PortStyle.symbol(definition.category))
                                        Text(definition.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if matches.isEmpty {
                    Text("No nodes match \u{201C}\(query)\u{201D}.").foregroundStyle(.secondary)
                }
            }
            .listStyle(.inset)
        }
        .frame(width: 320, height: 420)
        .onAppear { searchFocused = true }
    }
}

/// An overview of the whole graph with the visible area; click or drag to go there.
struct MinimapView: View {
    @Bindable var model: WorkflowEditorModel
    let viewSize: CGSize

    var body: some View {
        let geometry = model.geometry
        let nodes = model.document.nodes
        let visible = model.viewport.visibleRect(in: viewSize)
        let world = geometry.bounds(of: nodes).union(visible).insetBy(dx: -100, dy: -100)
        let size = CGSize(width: 180, height: 120)
        let scale = min(size.width / max(world.width, 1), size.height / max(world.height, 1))
        func map(_ rect: CGRect) -> CGRect {
            CGRect(x: (rect.minX - world.minX) * scale, y: (rect.minY - world.minY) * scale, width: rect.width * scale, height: rect.height * scale)
        }
        return Canvas { context, _ in
            for node in nodes {
                let rect = map(geometry.frame(of: node))
                context.fill(Path(rect), with: .color(model.selection.contains(node.id) ? .accentColor : .secondary.opacity(0.5)))
            }
            context.stroke(Path(map(visible)), with: .color(.accentColor), lineWidth: 1.5)
        }
        .frame(width: size.width, height: size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.15)))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            let target = CGPoint(x: value.location.x / scale + world.minX, y: value.location.y / scale + world.minY)
            model.viewport.origin = CGPoint(x: target.x - visible.width / 2, y: target.y - visible.height / 2)
        })
        .accessibilityLabel("Minimap")
        .accessibilityHint("Click to move the view there")
        .help("Overview: click or drag to move the view")
    }
}

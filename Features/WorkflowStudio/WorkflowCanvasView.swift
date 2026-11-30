import AppKit
import SwiftUI

/// The node canvas: a grid, all connections in one drawing pass, and the nodes near the visible
/// area, transformed together so panning and zooming move one layer instead of re-laying out nodes.
/// One gesture router decides what a drag does from what is under the pointer: a port starts a
/// connection, a node moves the selection, empty canvas draws a marquee (⌥-drag pans).
struct WorkflowCanvasView: View {
    @Bindable var model: WorkflowEditorModel
    /// Step numbers to show (Check Workflow); empty hides them.
    var stepNumbers: [NodeID: Int] = [:]
    /// Live or last-run state per node.
    var runDisplay: [NodeID: NodeRunDisplay] = [:]
    var modelName: (String) -> String? = { _ in nil }
    /// A connection dropped on empty canvas: offer nodes that can take it.
    var onDropOnEmpty: (PendingConnection) -> Void = { _ in }
    /// Space: open the add-node palette.
    var onAddNode: () -> Void = {}
    @State private var gesture: CanvasGesture?
    @State private var zoomAtPinchStart: Double?
    @FocusState private var focused: Bool

    enum CanvasGesture: Equatable {
        case moving(last: CGPoint)
        case wiring(from: PortRef, isInput: Bool, current: CGPoint)
        case marquee(start: CGPoint, current: CGPoint, additive: Bool)
        case panning(last: CGPoint)
        case pending(start: CGPoint)
    }

    /// Nodes are built for the visible area rounded out to tiles of this size, so panning within
    /// a tile changes nothing in the node layer and SwiftUI skips it entirely.
    static let buildTile: Double = 800
    /// Below this zoom, nodes are drawn as simple shapes in the same pass as the connections:
    /// their text would be too small to read, and hundreds of full views would slow panning.
    static let detailZoom: Double = 0.55

    var body: some View {
        GeometryReader { proxy in
            let viewport = model.viewport
            let visible = viewport.visibleRect(in: proxy.size)
            ZStack(alignment: .topLeading) {
                StudioTheme.canvas
                wires(viewport: viewport, visible: visible)
                if viewport.zoom >= Self.detailZoom {
                    NodesLayer(document: model.document, selection: model.selection, issues: model.report.issues,
                               buildRect: Self.tiled(visible), wiring: wiringKey, stepNumbers: stepNumbers, runDisplay: runDisplay,
                               model: model, modelName: modelName)
                        .equatable()
                        .frame(width: 1, height: 1, alignment: .topLeading)
                        .scaleEffect(viewport.zoom, anchor: .topLeading)
                        .offset(x: -viewport.origin.x * viewport.zoom, y: -viewport.origin.y * viewport.zoom)
                        .allowsHitTesting(false)
                }
                if case .marquee(let start, let current, _) = gesture {
                    let rect = CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                                      width: abs(current.x - start.x), height: abs(current.y - start.y))
                    Rectangle().fill(Color.accentColor.opacity(0.08))
                        .overlay(Rectangle().stroke(Color.accentColor.opacity(0.6), lineWidth: 1))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(dragGesture)
            .simultaneousGesture(magnifyGesture(size: proxy.size))
            .background(ScrollWheelMonitor { delta, location, zoom in
                if zoom {
                    model.viewport.zoom(by: 1 + delta.height / 200, around: location)
                } else {
                    model.viewport.pan(by: delta)
                }
            })
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(.delete) { model.deleteSelection(); return .handled }
            .onKeyPress(.deleteForward) { model.deleteSelection(); return .handled }
            .onKeyPress(.escape) { model.selection = []; model.selectedEdge = nil; return .handled }
            .onKeyPress(.space) { onAddNode(); return .handled }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                let step: Double = press.modifiers.contains(.shift) ? 40 : CanvasGeometry.gridSpacing
                switch press.key {
                case .leftArrow: model.nudgeSelection(-step, 0)
                case .rightArrow: model.nudgeSelection(step, 0)
                case .upArrow: model.nudgeSelection(0, -step)
                default: model.nudgeSelection(0, step)
                }
                return .handled
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Workflow canvas, \(model.document.nodes.count) nodes")
        }
    }

    // MARK: Layers

    private func wires(viewport: CanvasViewport, visible: CGRect) -> some View {
        let document = model.document
        let geometry = model.geometry
        let selectedEdge = model.selectedEdge
        let gesture = self.gesture
        let selection = model.selection
        let runDisplay = self.runDisplay
        let issues = Dictionary(model.report.errors.compactMap { issue in issue.node.map { ($0, true) } }, uniquingKeysWith: { a, _ in a })
        return Canvas { context, size in
            // Grid dots, skipped when zoomed far out.
            let spacing = 24.0
            if spacing * viewport.zoom >= 10 {
                var dots = Path()
                var x = (visible.minX / spacing).rounded(.down) * spacing
                while x <= visible.maxX {
                    var y = (visible.minY / spacing).rounded(.down) * spacing
                    while y <= visible.maxY {
                        let p = viewport.toView(CGPoint(x: x, y: y))
                        dots.addRect(CGRect(x: p.x - 0.75, y: p.y - 0.75, width: 1.5, height: 1.5))
                        y += spacing
                    }
                    x += spacing
                }
                context.fill(dots, with: .color(.primary.opacity(0.12)))
            }

            let nodes = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.id, $0) })
            // Group backgrounds.
            for group in document.groups {
                let members = group.nodes.compactMap { nodes[$0] }
                guard !members.isEmpty else { continue }
                let box = geometry.bounds(of: members).insetBy(dx: -16, dy: -36)
                let rect = CGRect(origin: viewport.toView(box.origin), size: CGSize(width: box.width * viewport.zoom, height: box.height * viewport.zoom))
                context.fill(Path(roundedRect: rect, cornerRadius: 12), with: .color(.accentColor.opacity(0.06)))
                context.stroke(Path(roundedRect: rect, cornerRadius: 12), with: .color(.accentColor.opacity(0.3)), lineWidth: 1)
                context.draw(Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary),
                             at: CGPoint(x: rect.minX + 10, y: rect.minY + 12), anchor: .leading)
            }

            for edge in document.edges {
                guard let source = nodes[edge.from.node], let target = nodes[edge.to.node],
                      let start = geometry.portPosition(edge.from.port, isInput: false, of: source),
                      let end = geometry.portPosition(edge.to.port, isInput: true, of: target) else { continue }
                let box = CGRect(x: min(start.x, end.x) - 80, y: min(start.y, end.y) - 10,
                                 width: abs(end.x - start.x) + 160, height: abs(end.y - start.y) + 20)
                guard box.intersects(visible) else { continue }
                let type = model.registry.definition(source.type)?.output(edge.from.port)?.type ?? .string
                let (c1, c2) = CanvasGeometry.wireControls(from: start, to: end)
                var path = Path()
                path.move(to: viewport.toView(start))
                path.addCurve(to: viewport.toView(end), control1: viewport.toView(c1), control2: viewport.toView(c2))
                let selected = edge.id == selectedEdge
                context.stroke(path, with: .color(PortStyle.color(type).opacity(selected ? 1 : 0.75)),
                               style: StrokeStyle(lineWidth: (selected ? 4 : 2) * max(viewport.zoom, 0.6), lineCap: .round,
                                                  dash: type.isEngineHandle ? [] : []))
            }

            if viewport.zoom < Self.detailZoom {
                // Zoomed out: nodes as simple shapes with their titles.
                for node in document.nodes {
                    let frame = geometry.frame(of: node)
                    guard frame.intersects(visible) else { continue }
                    let rect = CGRect(origin: viewport.toView(frame.origin),
                                      size: CGSize(width: frame.width * viewport.zoom, height: frame.height * viewport.zoom))
                    let shape = Path(roundedRect: rect, cornerRadius: 4)
                    context.fill(shape, with: .color(StudioTheme.panel))
                    let status = runDisplay[node.id]?.status
                    let failed = status.map { if case .failed = $0 { return true } else { return false } } ?? false
                    let hasError = issues[node.id] == true || failed
                    let selected = selection.contains(node.id) || status == .running
                    let done = status == .succeeded
                    context.stroke(shape, with: .color(hasError ? .red : selected ? .accentColor : done ? .green : .primary.opacity(0.25)),
                                   lineWidth: hasError || selected || done ? 2 : 1)
                    if viewport.zoom >= 0.3 {
                        let title = node.title ?? model.registry.definition(node.type)?.displayName ?? node.type.rawValue
                        context.draw(Text(title).font(.system(size: 11, weight: .semibold)),
                                     in: rect.insetBy(dx: 4, dy: 3))
                    }
                }
            }

            if case .wiring(let from, let isInput, let current)? = gesture, let node = nodes[from.node],
               let anchor = geometry.portPosition(from.port, isInput: isInput, of: node) {
                let start = isInput ? current : viewport.toView(anchor)
                let end = isInput ? viewport.toView(anchor) : current
                let (c1, c2) = CanvasGeometry.wireControls(from: start, to: end)
                var path = Path()
                path.move(to: start)
                path.addCurve(to: end, control1: c1, control2: c2)
                context.stroke(path, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 4]))
            }
        }
        .allowsHitTesting(false)
    }

    /// The visible rectangle rounded out to whole tiles.
    static func tiled(_ rect: CGRect) -> CGRect {
        let tile = buildTile
        let minX = (rect.minX / tile).rounded(.down) * tile - tile / 2, minY = (rect.minY / tile).rounded(.down) * tile - tile / 2
        let maxX = (rect.maxX / tile).rounded(.up) * tile + tile / 2, maxY = (rect.maxY / tile).rounded(.up) * tile + tile / 2
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Identifies the connection being dragged (not its pointer position), for port highlighting.
    private var wiringKey: NodesLayer.Wiring? {
        if case .wiring(let from, let isInput, _)? = gesture { return NodesLayer.Wiring(from: from, isInput: isInput) }
        return nil
    }

    // MARK: Gestures

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                focused = true
                let viewport = model.viewport
                switch gesture {
                case nil:
                    gesture = .pending(start: value.startLocation)
                    begin(at: value.startLocation)
                    if value.translation != .zero { update(to: value.location, viewport: viewport) }
                default:
                    update(to: value.location, viewport: viewport)
                }
            }
            .onEnded { value in
                finish(at: value.location)
                gesture = nil
            }
    }

    private func begin(at location: CGPoint) {
        let modifiers = NSEvent.modifierFlags
        let point = model.viewport.toCanvas(location)
        switch model.geometry.hitTest(point, in: model.document, wireTolerance: 6 / model.viewport.zoom) {
        case .port(let ref, let isInput):
            // Dragging from a connected input picks up its connection, to move or remove it.
            if isInput, let existing = model.document.incoming(ref.node).first(where: { $0.to.port == ref.port }) {
                model.disconnect(existing.id)
                gesture = .wiring(from: existing.from, isInput: false, current: location)
            } else {
                gesture = .wiring(from: ref, isInput: isInput, current: location)
            }
        case .node(let id):
            if modifiers.contains(.command) || modifiers.contains(.shift) {
                if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
            } else if !model.selection.contains(id) {
                model.selection = [id]
            }
            model.selectedEdge = nil
            model.beginChange(model.selection.count == 1 ? "Move Node" : "Move \(model.selection.count) Nodes")
            gesture = .moving(last: location)
        case .edge(let id):
            model.selection = []
            model.selectedEdge = id
            gesture = nil
        case .empty:
            if modifiers.contains(.option) {
                gesture = .panning(last: location)
            } else {
                if !modifiers.contains(.shift) && !modifiers.contains(.command) {
                    model.selection = []
                    model.selectedEdge = nil
                }
                gesture = .marquee(start: location, current: location, additive: modifiers.contains(.shift) || modifiers.contains(.command))
            }
        }
    }

    private func update(to location: CGPoint, viewport: CanvasViewport) {
        switch gesture {
        case .moving(let last)?:
            let ids = model.selection
            let dx = (location.x - last.x) / viewport.zoom, dy = (location.y - last.y) / viewport.zoom
            model.updateChange { $0.moveNodes(ids, by: dx, dy) }
            gesture = .moving(last: location)
        case .wiring(let from, let isInput, _)?:
            gesture = .wiring(from: from, isInput: isInput, current: location)
        case .marquee(let start, _, let additive)?:
            gesture = .marquee(start: start, current: location, additive: additive)
        case .panning(let last)?:
            model.viewport.pan(by: CGSize(width: location.x - last.x, height: location.y - last.y))
            gesture = .panning(last: location)
        default:
            break
        }
    }

    private func finish(at location: CGPoint) {
        switch gesture {
        case .moving?:
            let ids = model.selection
            model.updateChange { document in
                let snapped = Dictionary(uniqueKeysWithValues: document.nodes.filter { ids.contains($0.id) }
                    .map { ($0.id, CanvasGeometry.snapped($0.position)) })
                document.setPositions(snapped)
            }
            model.endChange()
        case .wiring(let from, let isInput, _)?:
            let point = model.viewport.toCanvas(location)
            switch model.geometry.hitTest(point, in: model.document) {
            case .port(let target, let targetIsInput) where targetIsInput != isInput:
                if isInput { model.connect(target, from) } else { model.connect(from, target) }
            case .empty:
                if let node = model.document.node(from.node), let definition = model.definition(of: node),
                   let type = (isInput ? definition.input(from.port) : definition.output(from.port))?.type {
                    onDropOnEmpty(PendingConnection(from: from, fromInput: isInput, type: type, at: CanvasPoint(x: point.x, y: point.y)))
                }
            default:
                break
            }
        case .marquee(let start, let current, let additive)?:
            let a = model.viewport.toCanvas(start), b = model.viewport.toCanvas(current)
            let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            let hit = Set(model.geometry.nodes(in: rect, of: model.document))
            model.selection = additive ? model.selection.union(hit) : hit
        default:
            break
        }
    }

    private func magnifyGesture(size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = zoomAtPinchStart ?? model.viewport.zoom
                if zoomAtPinchStart == nil { zoomAtPinchStart = base }
                let target = base * value.magnification
                model.viewport.zoom(by: target / model.viewport.zoom, around: value.startLocation)
            }
            .onEnded { _ in zoomAtPinchStart = nil }
    }
}

/// Two-finger scrolling pans the canvas; ⌘-scroll zooms. SwiftUI on macOS 14 has no scroll-wheel
/// callback for arbitrary views, so a local event monitor reads scroll events over this view only.
struct ScrollWheelMonitor: NSViewRepresentable {
    let handler: (CGSize, CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handler = handler
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) { view.handler = handler }

    final class MonitorView: NSView {
        var handler: ((CGSize, CGPoint, Bool) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(local) else { return event }
                let flipped = CGPoint(x: local.x, y: self.isFlipped ? local.y : self.bounds.height - local.y)
                let scale: Double = event.hasPreciseScrollingDeltas ? 1 : 10
                self.handler?(CGSize(width: event.scrollingDeltaX * scale, height: event.scrollingDeltaY * scale), flipped,
                              event.modifierFlags.contains(.command))
                return nil
            }
        }

        override func removeFromSuperview() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            super.removeFromSuperview()
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// The node views for one tile-aligned area. Equatable on what it shows, so a pan within the
/// area doesn't rebuild it; only the transform applied by the canvas changes.
struct NodesLayer: View, Equatable {
    struct Wiring: Equatable { var from: PortRef; var isInput: Bool }

    let document: WorkflowDocument
    let selection: Set<NodeID>
    let issues: [ValidationIssue]
    let buildRect: CGRect
    let wiring: Wiring?
    let stepNumbers: [NodeID: Int]
    let runDisplay: [NodeID: NodeRunDisplay]
    let model: WorkflowEditorModel
    let modelName: (String) -> String?

    static func == (a: NodesLayer, b: NodesLayer) -> Bool {
        a.buildRect == b.buildRect && a.selection == b.selection && a.wiring == b.wiring && a.stepNumbers == b.stepNumbers
            && a.runDisplay == b.runDisplay
            && a.issues == b.issues && a.document == b.document
    }

    var body: some View {
        let geometry = model.geometry
        let connected = connectedPorts()
        let targets = acceptingPorts()
        let issuesByNode = Dictionary(grouping: issues.filter { $0.node != nil }) { $0.node! }
        ZStack(alignment: .topLeading) {
            ForEach(document.nodes.filter { geometry.frame(of: $0).intersects(buildRect) }) { node in
                let definition = model.registry.definition(node.type)
                NodeView(node: node, definition: definition, isSelected: selection.contains(node.id),
                         issues: issuesByNode[node.id] ?? [], connectedPorts: connected[node.id] ?? [],
                         acceptingPorts: targets.accept[node.id] ?? [], refusingPorts: targets.refuse[node.id] ?? [],
                         stepNumber: stepNumbers[node.id],
                         summary: NodeSummary.text(for: node, definition: definition, modelName: modelName),
                         run: runDisplay[node.id])
                    .offset(x: node.position.x, y: node.position.y)
            }
        }
    }

    /// "in:port" / "out:port" keys of connected ports, per node.
    private func connectedPorts() -> [NodeID: Set<String>] {
        var result: [NodeID: Set<String>] = [:]
        for edge in document.edges {
            result[edge.from.node, default: []].insert("out:" + edge.from.port)
            result[edge.to.node, default: []].insert("in:" + edge.to.port)
        }
        return result
    }

    /// While a connection is dragged: which ports would accept it and which would refuse.
    private func acceptingPorts() -> (accept: [NodeID: Set<String>], refuse: [NodeID: Set<String>]) {
        guard let wiring else { return ([:], [:]) }
        var accept: [NodeID: Set<String>] = [:], refuse: [NodeID: Set<String>] = [:]
        for node in document.nodes where node.id != wiring.from.node && model.geometry.frame(of: node).intersects(buildRect) {
            guard let definition = model.registry.definition(node.type) else { continue }
            for port in wiring.isInput ? definition.outputs : definition.inputs {
                let ref = PortRef(node: node.id, port: port.id)
                let refusal = wiring.isInput
                    ? document.connectionRefusal(from: ref, to: wiring.from, registry: model.registry)
                    : document.connectionRefusal(from: wiring.from, to: ref, registry: model.registry)
                let key = (wiring.isInput ? "out:" : "in:") + port.id
                if refusal == nil { accept[node.id, default: []].insert(key) } else { refuse[node.id, default: []].insert(key) }
            }
        }
        return (accept, refuse)
    }
}

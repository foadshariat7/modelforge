import CoreGraphics
import Foundation

/// Where the canvas is looking: the canvas point shown at the view's top-left corner, and the zoom.
nonisolated struct CanvasViewport: Equatable, Sendable {
    static let zoomRange: ClosedRange<Double> = 0.25...2

    var origin = CGPoint(x: -80, y: -80)
    var zoom: Double = 1

    func toView(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - origin.x) * zoom, y: (point.y - origin.y) * zoom)
    }

    func toCanvas(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / zoom + origin.x, y: point.y / zoom + origin.y)
    }

    /// The part of the canvas a view of `size` shows.
    func visibleRect(in size: CGSize) -> CGRect {
        CGRect(origin: origin, size: CGSize(width: size.width / zoom, height: size.height / zoom))
    }

    /// Zooms by `factor`, keeping the canvas point under `anchor` (view coordinates) in place.
    mutating func zoom(by factor: Double, around anchor: CGPoint) {
        let fixed = toCanvas(anchor)
        zoom = min(max(zoom * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        origin = CGPoint(x: fixed.x - anchor.x / zoom, y: fixed.y - anchor.y / zoom)
    }

    /// Pans by a distance in view points.
    mutating func pan(by delta: CGSize) {
        origin.x -= delta.width / zoom
        origin.y -= delta.height / zoom
    }

    /// Shows all of `bounds` in a view of `size`, with a margin, without zooming in past 1×.
    mutating func fit(_ bounds: CGRect, in size: CGSize, margin: Double = 60) {
        guard bounds.width > 0, bounds.height > 0, size.width > 2 * margin, size.height > 2 * margin else { return }
        let scale = min((size.width - 2 * margin) / bounds.width, (size.height - 2 * margin) / bounds.height)
        zoom = min(max(scale, Self.zoomRange.lowerBound), 1)
        origin = CGPoint(x: bounds.midX - size.width / 2 / zoom, y: bounds.midY - size.height / 2 / zoom)
    }
}

/// Node sizes, port positions, wire shapes, hit testing and layout, all in canvas coordinates.
/// Pure, so the editor's geometry is tested without drawing anything.
nonisolated struct CanvasGeometry: Sendable {
    static let nodeWidth: Double = 220
    static let headerHeight: Double = 30
    static let portRowHeight: Double = 22
    static let summaryHeight: Double = 22
    static let padding: Double = 8
    static let portHitRadius: Double = 9
    static let gridSpacing: Double = 8

    var registry: NodeRegistry

    func size(of node: WorkflowNode) -> CGSize {
        let definition = registry.definition(node.type)
        let rows = max(definition?.inputs.count ?? 0, definition?.outputs.count ?? 0)
        return CGSize(width: Self.nodeWidth,
                      height: Self.headerHeight + Double(rows) * Self.portRowHeight + Self.summaryHeight + Self.padding)
    }

    func frame(of node: WorkflowNode) -> CGRect {
        CGRect(origin: CGPoint(x: node.position.x, y: node.position.y), size: size(of: node))
    }

    /// The centre of a port's dot. Inputs sit on the left edge, outputs on the right.
    func portPosition(_ port: String, isInput: Bool, of node: WorkflowNode) -> CGPoint? {
        guard let definition = registry.definition(node.type) else { return nil }
        let ports = isInput ? definition.inputs : definition.outputs
        guard let index = ports.firstIndex(where: { $0.id == port }) else { return nil }
        let x = node.position.x + (isInput ? 0 : Self.nodeWidth)
        let y = node.position.y + Self.headerHeight + (Double(index) + 0.5) * Self.portRowHeight
        return CGPoint(x: x, y: y)
    }

    /// The two ends of a connection.
    func endpoints(of edge: WorkflowEdge, in document: WorkflowDocument) -> (CGPoint, CGPoint)? {
        guard let source = document.node(edge.from.node), let target = document.node(edge.to.node),
              let start = portPosition(edge.from.port, isInput: false, of: source),
              let end = portPosition(edge.to.port, isInput: true, of: target) else { return nil }
        return (start, end)
    }

    /// Control points of the cubic curve drawn for a connection (horizontal tangents).
    static func wireControls(from start: CGPoint, to end: CGPoint) -> (CGPoint, CGPoint) {
        let pull = max(40, abs(end.x - start.x) * 0.5)
        return (CGPoint(x: start.x + pull, y: start.y), CGPoint(x: end.x - pull, y: end.y))
    }

    /// Points along a connection, for hit testing and the minimap.
    static func wirePoints(from start: CGPoint, to end: CGPoint, segments: Int = 24) -> [CGPoint] {
        let (c1, c2) = wireControls(from: start, to: end)
        return (0...segments).map { step in
            let t = Double(step) / Double(segments), u = 1 - t
            let x = u * u * u * start.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x
            let y = u * u * u * start.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y
            return CGPoint(x: x, y: y)
        }
    }

    /// Everything the canvas can contain, front to back.
    enum Hit: Equatable {
        case port(PortRef, isInput: Bool)
        case node(NodeID)
        case edge(UUID)
        case empty
    }

    /// What is under a canvas point. Ports win over nodes (they overlap node edges), nodes over
    /// connections; later nodes are drawn on top, so they are tested first.
    func hitTest(_ point: CGPoint, in document: WorkflowDocument, wireTolerance: Double = 6) -> Hit {
        for node in document.nodes.reversed() {
            guard let definition = registry.definition(node.type) else { continue }
            for input in definition.inputs {
                if let position = portPosition(input.id, isInput: true, of: node), distance(position, point) <= Self.portHitRadius {
                    return .port(PortRef(node: node.id, port: input.id), isInput: true)
                }
            }
            for output in definition.outputs {
                if let position = portPosition(output.id, isInput: false, of: node), distance(position, point) <= Self.portHitRadius {
                    return .port(PortRef(node: node.id, port: output.id), isInput: false)
                }
            }
        }
        if let node = document.nodes.reversed().first(where: { frame(of: $0).contains(point) }) {
            return .node(node.id)
        }
        // The nearest connection within the tolerance, so crowded wires pick the one under the pointer.
        var nearest: (id: UUID, distance: Double)?
        for edge in document.edges {
            guard let (start, end) = endpoints(of: edge, in: document) else { continue }
            let box = CGRect(x: min(start.x, end.x) - 60, y: min(start.y, end.y) - wireTolerance,
                             width: abs(end.x - start.x) + 120, height: abs(end.y - start.y) + 2 * wireTolerance)
            guard box.contains(point) else { continue }
            let points = Self.wirePoints(from: start, to: end)
            for (a, b) in zip(points, points.dropFirst()) {
                let distance = Self.distance(from: point, toSegment: a, b)
                if distance <= wireTolerance, distance < (nearest?.distance ?? .infinity) { nearest = (edge.id, distance) }
            }
        }
        return nearest.map { .edge($0.id) } ?? .empty
    }

    /// Nodes touched by a marquee rectangle.
    func nodes(in rect: CGRect, of document: WorkflowDocument) -> [NodeID] {
        document.nodes.filter { frame(of: $0).intersects(rect) }.map(\.id)
    }

    /// The box around the given nodes (all nodes when empty).
    func bounds(of nodes: [WorkflowNode]) -> CGRect {
        nodes.map(frame(of:)).reduce(CGRect.null) { $0.union($1) }
    }

    // MARK: Layout

    /// Columns by depth (longest path from a node with no inputs), rows in document order.
    /// Gives a readable left-to-right arrangement for "Tidy Up".
    func tidyPositions(for document: WorkflowDocument, columnGap: Double = 80, rowGap: Double = 40) -> [NodeID: CanvasPoint] {
        var depth: [NodeID: Int] = [:]
        func resolve(_ id: NodeID, _ visiting: Set<NodeID>) -> Int {
            if let known = depth[id] { return known }
            if visiting.contains(id) { return 0 } // cycles are reported by validation; lay them out anyway
            let parents = document.incoming(id).map(\.from.node)
            let value = parents.map { resolve($0, visiting.union([id])) + 1 }.max() ?? 0
            depth[id] = value
            return value
        }
        for node in document.nodes { _ = resolve(node.id, []) }
        var nextY: [Int: Double] = [:]
        var positions: [NodeID: CanvasPoint] = [:]
        for node in document.nodes {
            let column = depth[node.id] ?? 0
            let y = nextY[column] ?? 0
            positions[node.id] = CanvasPoint(x: Double(column) * (Self.nodeWidth + columnGap), y: y)
            nextY[column] = y + size(of: node).height + rowGap
        }
        return positions
    }

    enum Alignment { case left, right, top, bottom, centerX, centerY, distributeX, distributeY }

    /// New positions for `nodes` aligned or evenly distributed.
    func aligned(_ nodes: [WorkflowNode], _ alignment: Alignment) -> [NodeID: CanvasPoint] {
        guard nodes.count > 1 else { return [:] }
        let frames = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, frame(of: $0)) })
        let box = bounds(of: nodes)
        var result: [NodeID: CanvasPoint] = [:]
        switch alignment {
        case .left, .right, .top, .bottom, .centerX, .centerY:
            for node in nodes {
                let frame = frames[node.id]!
                var point = node.position
                switch alignment {
                case .left: point.x = box.minX
                case .right: point.x = box.maxX - frame.width
                case .top: point.y = box.minY
                case .bottom: point.y = box.maxY - frame.height
                case .centerX: point.x = box.midX - frame.width / 2
                case .centerY: point.y = box.midY - frame.height / 2
                default: break
                }
                result[node.id] = point
            }
        case .distributeX, .distributeY:
            let horizontal = alignment == .distributeX
            let sorted = nodes.sorted { horizontal ? $0.position.x < $1.position.x : $0.position.y < $1.position.y }
            let total = sorted.map { horizontal ? frames[$0.id]!.width : frames[$0.id]!.height }.reduce(0, +)
            let gap = ((horizontal ? box.width : box.height) - total) / Double(sorted.count - 1)
            var cursor = horizontal ? box.minX : box.minY
            for node in sorted {
                var point = node.position
                if horizontal { point.x = cursor } else { point.y = cursor }
                result[node.id] = point
                cursor += (horizontal ? frames[node.id]!.width : frames[node.id]!.height) + gap
            }
        }
        return result
    }

    static func snapped(_ point: CanvasPoint) -> CanvasPoint {
        CanvasPoint(x: (point.x / gridSpacing).rounded() * gridSpacing, y: (point.y / gridSpacing).rounded() * gridSpacing)
    }

    // MARK: Math

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }
}

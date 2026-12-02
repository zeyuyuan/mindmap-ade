import AppKit
import MindMapCore

/// A route can try several curves through the same neighborhood. Index the measured cards once per layout.
struct RelationshipObstacleIndex {
    private struct Entry {
        let id: UUID
        let frame: CGRect
        let furthestEnd: CGFloat
    }

    private let vertical: Bool
    private let entries: [Entry]

    init(_ layout: MapLayout) {
        let vertical = layout.bounds.height >= layout.bounds.width
        self.vertical = vertical
        let ordered = layout.nodes.values.sorted {
            vertical ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX
        }
        var furthest = -CGFloat.infinity
        entries = ordered.map { node in
            furthest = max(furthest, vertical ? node.frame.maxY : node.frame.maxX)
            return Entry(id: node.id, frame: node.frame, furthestEnd: furthest)
        }
    }

    func nodes(in rect: CGRect) -> [UUID] {
        let start = vertical ? rect.minY : rect.minX
        let end = vertical ? rect.maxY : rect.maxX
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].furthestEnd < start { low = mid + 1 } else { high = mid }
        }
        var ids: [UUID] = []
        for entry in entries[low...] {
            if (vertical ? entry.frame.minY : entry.frame.minX) > end { break }
            if entry.frame.intersects(rect) { ids.append(entry.id) }
        }
        return ids
    }
}

private final class RelationshipLayer {
    let layer = CALayer()
    private let shaft = CAShapeLayer()
    private let head = CAShapeLayer()
    private let label = CATextLayer()

    init() {
        for shape in [shaft, head] {
            shape.fillColor = nil
            shape.lineCap = .round
            shape.lineJoin = .round
            layer.addSublayer(shape)
        }
        shaft.lineDashPattern = CanvasStyle.relationshipDash
        layer.addSublayer(label)
        label.alignmentMode = .center
        label.truncationMode = .end
        label.font = CanvasStyle.relationshipLabelFont
        label.fontSize = CanvasStyle.relationshipLabelFont.pointSize
    }

    func update(
        _ route: RelationshipRoute, text: String, selected: Bool, dimmed: Bool, scale: CGFloat, backing: CGFloat
    ) {
        if shaft.path !== route.path {
            shaft.path = route.path
            head.path = route.head
        }
        let color = (selected ? NSColor.controlAccentColor : CanvasStyle.relationshipColor).cgColor
        shaft.strokeColor = color
        head.strokeColor = color
        shaft.lineWidth =
            (selected ? CanvasStyle.highlightedEdgeWidth : CanvasStyle.relationshipWidth) / max(0.6, scale)
        head.lineWidth = shaft.lineWidth
        layer.opacity = dimmed ? CanvasStyle.unfocusedBranchOpacity : 1
        label.isHidden = text.isEmpty || scale < CanvasStyle.textDetailScale
        if !label.isHidden {
            if label.string as? String != text { label.string = text }
            label.foregroundColor = color
            label.contentsScale = backing * max(1, ceil(scale))
            let font = CanvasStyle.relationshipLabelFont
            let height = ceil(font.ascender - font.descender + font.leading)
            label.frame = CGRect(
                x: route.labelFrame.minX, y: route.labelFrame.midY - height / 2, width: route.labelFrame.width + 1,
                height: height)
        }
    }
}

final class RelationshipRenderer {
    private struct Routed {
        let arrow: TopicRelationship
        let source: CGRect
        let target: CGRect
        let route: RelationshipRoute
    }

    let layer = CALayer()
    private var routes: [UUID: Routed] = [:]
    private var layers: [UUID: RelationshipLayer] = [:]
    private let preview = RelationshipLayer()
    private var bendPreview: (id: UUID, route: RelationshipRoute)?
    private var previousLayout: MapLayout?
    private var obstacleIndex: RelationshipObstacleIndex?
    private var uncachedRouteCount = 0
    private var lastRevision: Int?
    private var previousDragBounds: [CGRect] = []
    private(set) var bounds = CGRect.null

    func route(for id: UUID) -> RelationshipRoute? { bendPreview?.id == id ? bendPreview?.route : routes[id]?.route }

    func showPreview(_ route: RelationshipRoute?, in world: CALayer, scale: CGFloat, backing: CGFloat) {
        guard let route else {
            preview.layer.removeFromSuperlayer()
            return
        }
        if preview.layer.superlayer == nil {
            preview.layer.zPosition = -1
            world.addSublayer(preview.layer)
        }
        preview.update(route, text: "", selected: true, dimmed: false, scale: scale, backing: backing)
    }

    func previewBend(_ id: UUID, offset: CGSize, layout: MapLayout, scale: CGFloat, backing: CGFloat) {
        guard let entry = routes[id], let shape = layers[id] else { return }
        var arrow = entry.arrow
        arrow.bend = offset
        let obstacles = previousLayout?.snapshotID == layout.snapshotID ? obstacleIndex : nil
        let route = RelationshipRoute.make(
            arrow: arrow, from: entry.source, to: entry.target, layout: layout, obstacles: obstacles)
        bendPreview = (id, route)
        shape.update(route, text: arrow.label, selected: true, dimmed: false, scale: scale, backing: backing)
    }

    func visibleIDs(in rect: CGRect) -> [UUID] {
        layers.keys.filter { routes[$0]?.route.bounds.intersects(rect) == true }
    }

    func hitTest(_ point: CGPoint, scale: CGFloat, selected: UUID?) -> UUID? {
        func hits(_ id: UUID) -> Bool {
            route(for: id)?.contains(
                point, radius: CanvasStyle.relationshipHitRadius / scale,
                showsLabel: scale >= CanvasStyle.textDetailScale) == true
        }
        if let selected, layers[selected] != nil, hits(selected) { return selected }
        return layers.keys.first(where: hits)
    }

    func update(
        board: MindMapBoard, revision: Int?, layout: MapLayout, query: CGRect, drag: MapDragPreview?,
        selected: UUID?, focused: Set<UUID>?, scale: CGFloat, backing: CGFloat
    ) {
        bendPreview = nil
        guard !board.relationships.isEmpty || !routes.isEmpty else { return }
        let layoutChanged = previousLayout?.snapshotID != layout.snapshotID
        if layoutChanged || revision == nil || lastRevision != revision || drag != nil || !previousDragBounds.isEmpty {
            lastRevision = revision
            var affected = previousDragBounds
            if layoutChanged || board.relationships.isEmpty {
                obstacleIndex = nil
                uncachedRouteCount = 0
            }
            if layoutChanged, let previousLayout, !routes.isEmpty {
                affected += changedObstacleBounds(from: previousLayout, to: layout)
            }
            previousLayout = board.relationships.isEmpty ? nil : layout
            // An unrelated card moving into or out of a curve can also change its automatic route.
            var moved: [CGRect] = []
            if let drag {
                let original = drag.topLevelIDs.reduce(CGRect.null) { bounds, id in
                    bounds.union(layout.nodes[id]?.subtreeBounds ?? .null)
                }
                moved = [original, original.offsetBy(dx: drag.offset.width, dy: drag.offset.height)]
            }
            updateRoutes(board: board, layout: layout, drag: drag, obstaclesChangedIn: affected + moved)
            previousDragBounds = moved
        }
        var visible = Set<UUID>()
        for (id, entry) in routes where entry.route.bounds.intersects(query) {
            visible.insert(id)
            let shape = layers[id] ?? RelationshipLayer()
            if layers[id] == nil {
                layers[id] = shape
                layer.addSublayer(shape.layer)
            }
            let dimmed = focused.map { !$0.contains(entry.arrow.source) || !$0.contains(entry.arrow.target) } ?? false
            shape.update(
                entry.route, text: entry.arrow.label, selected: selected == id, dimmed: dimmed, scale: scale,
                backing: backing)
        }
        for id in Set(layers.keys).subtracting(visible) {
            layers.removeValue(forKey: id)?.layer.removeFromSuperlayer()
        }
    }

    private func changedObstacleBounds(from old: MapLayout, to new: MapLayout) -> [CGRect] {
        // Keep independent trees and the two ends of a move separate, even when they span the viewport.
        var before: [UUID: CGRect] = [:]
        var after: [UUID: CGRect] = [:]
        for (id, node) in new.nodes {
            if let prior = old.nodes[id] {
                guard
                    node.frame != prior.frame || node.side != prior.side || node.depth != prior.depth
                        || node.children != prior.children
                else { continue }
                before[prior.rootID] = before[prior.rootID, default: .null].union(prior.frame)
            }
            after[node.rootID] = after[node.rootID, default: .null].union(node.frame)
        }
        for (id, node) in old.nodes where new.nodes[id] == nil {
            before[node.rootID] = before[node.rootID, default: .null].union(node.frame)
        }
        return Array(before.values) + after.values
    }

    private func updateRoutes(
        board: MindMapBoard, layout: MapLayout, drag: MapDragPreview?, obstaclesChangedIn areas: [CGRect]
    ) {
        func frame(_ id: UUID) -> CGRect? {
            guard let frame = layout.nodes[id]?.frame else { return nil }
            guard let drag, drag.movedIDs.contains(id) else { return frame }
            return frame.offsetBy(dx: drag.offset.width, dy: drag.offset.height)
        }
        bounds = .null
        for id in routes.keys where board.relationships[id] == nil { routes.removeValue(forKey: id) }
        for (id, arrow) in board.relationships {
            guard let source = frame(arrow.source), let target = frame(arrow.target) else {
                routes.removeValue(forKey: id)
                continue
            }
            if let cached = routes[id], cached.arrow == arrow, cached.source == source, cached.target == target,
                !areas.contains(where: cached.route.obstacleBounds.intersects)
            {
                bounds = bounds.union(cached.route.bounds)
                continue
            }
            if obstacleIndex == nil {
                // A single changed arrow can use the tree directly. Amortize sorting over repeated routing.
                uncachedRouteCount += 1
                if uncachedRouteCount >= 4 { obstacleIndex = RelationshipObstacleIndex(layout) }
            }
            let route = RelationshipRoute.make(
                arrow: arrow, from: source, to: target, layout: layout, drag: drag, obstacles: obstacleIndex)
            routes[id] = Routed(arrow: arrow, source: source, target: target, route: route)
            bounds = bounds.union(route.bounds)
        }
    }
}

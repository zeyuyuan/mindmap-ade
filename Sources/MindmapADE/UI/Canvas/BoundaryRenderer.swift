import AppKit
import MindMapCore

struct BoundaryGeometry {
    let frame: CGRect
    let path: CGPath
    let titleFrame: CGRect
    var bounds: CGRect { titleFrame.width > 0 ? frame.union(titleFrame) : frame }

    static func outline(around content: CGRect) -> CGRect {
        CGRect(
            x: content.minX - CanvasStyle.boundarySidePadding, y: content.minY - CanvasStyle.boundaryTopPadding,
            width: content.width + 2 * CanvasStyle.boundarySidePadding,
            height: content.height + CanvasStyle.boundaryTopPadding + CanvasStyle.boundaryBottomPadding)
    }

    init(frame: CGRect, title: String) {
        self.frame = frame
        path = CGPath(
            roundedRect: frame, cornerWidth: CanvasStyle.boundaryRadius, cornerHeight: CanvasStyle.boundaryRadius,
            transform: nil)
        let font = CanvasStyle.boundaryTitleFont
        let height = ceil(font.ascender - font.descender + font.leading)
        let width =
            title.isEmpty
            ? 0
            : min(
                CanvasStyle.boundaryTitleMaxWidth, frame.width - 2 * CanvasStyle.boundaryTitleInset,
                ceil((title as NSString).size(withAttributes: [.font: font]).width) + 2 * CanvasStyle.boundaryTitleGap)
        titleFrame = CGRect(
            x: frame.minX + CanvasStyle.boundaryTitleInset, y: frame.minY - height / 2,
            width: max(0, width), height: height)
    }

    func contains(_ point: CGPoint, scale: CGFloat) -> Bool {
        let radius = CanvasStyle.relationshipHitRadius / scale
        guard bounds.insetBy(dx: -radius, dy: -radius).contains(point) else { return false }
        if titleFrame.width > 0, scale >= CanvasStyle.textDetailScale, titleFrame.contains(point) { return true }
        if frame.insetBy(dx: radius + CanvasStyle.boundaryRadius, dy: radius + CanvasStyle.boundaryRadius).contains(
            point)
        {
            return false
        }
        return path.copy(strokingWithWidth: 2 * radius, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(
            point)
    }
}

private final class BoundaryLayer {
    let outline = CAShapeLayer()
    private let title = CATextLayer()

    init() {
        outline.fillColor = nil
        title.font = CanvasStyle.boundaryTitleFont
        title.fontSize = CanvasStyle.boundaryTitleFont.pointSize
        title.alignmentMode = .center
        title.truncationMode = .end
        outline.addSublayer(title)
    }

    func update(
        _ geometry: BoundaryGeometry, text: String, selected: Bool, focused: Bool, scale: CGFloat, backing: CGFloat
    ) {
        if outline.path !== geometry.path { outline.path = geometry.path }
        outline.strokeColor = (selected ? NSColor.controlAccentColor : CanvasStyle.boundaryColor).cgColor
        outline.lineWidth = (selected ? CanvasStyle.selectedBorderWidth : CanvasStyle.borderWidth) / max(0.6, scale)
        outline.opacity = focused ? 1 : CanvasStyle.unfocusedBranchOpacity
        title.isHidden = text.isEmpty || scale < CanvasStyle.textDetailScale
        if !title.isHidden {
            if title.string as? String != text { title.string = text }
            title.frame = geometry.titleFrame
            title.contentsScale = backing * max(1, ceil(scale))
            title.foregroundColor = (selected ? NSColor.controlAccentColor : NSColor.labelColor).cgColor
            title.backgroundColor = CanvasStyle.canvasBackgroundColor.cgColor
        }
    }
}

final class BoundaryRenderer {
    let layer = CALayer()
    private struct Entry {
        let geometry: BoundaryGeometry
        let title: String
    }

    private var entries: [UUID: Entry] = [:]
    private var drawingOrder: [UUID] = []
    private var foldedExtents: [UUID: CGRect] = [:]
    private var summaryWidths: [UUID: CGFloat] = [:]
    private var layers: [UUID: BoundaryLayer] = [:]
    private var snapshot: UUID?
    private var revision: Int?
    private var wasDragging = false
    private(set) var bounds = CGRect.null

    func geometry(for id: UUID) -> BoundaryGeometry? { entries[id]?.geometry }

    func visibleIDs(in rect: CGRect) -> [UUID] {
        layers.keys.filter { entries[$0]?.geometry.bounds.intersects(rect) == true }
    }

    func hitTest(_ point: CGPoint, scale: CGFloat, selected: UUID?) -> UUID? {
        if let selected, layers[selected] != nil, entries[selected]?.geometry.contains(point, scale: scale) == true {
            return selected
        }
        // A narrower group remains selectable where two boundaries share a border.
        var hit: UUID?
        var area = CGFloat.infinity
        for id in layers.keys {
            guard let geometry = entries[id]?.geometry, geometry.frame.width * geometry.frame.height < area,
                geometry.contains(point, scale: scale)
            else { continue }
            hit = id
            area = geometry.frame.width * geometry.frame.height
        }
        return hit
    }

    func update(
        board: MindMapBoard, revision: Int?, layout: MapLayout, query: CGRect,
        drag: MapDragPreview?, selected: UUID?, focused: Set<UUID>?, summaries: [UUID: AgentBranchSummary],
        scale: CGFloat, backing: CGFloat
    ) {
        guard !board.boundaries.isEmpty || !entries.isEmpty || !layers.isEmpty else { return }
        let layoutChanged = snapshot != layout.snapshotID
        let boardChanged = revision == nil || self.revision != revision
        let widths = summaries.mapValues(\.width)
        let decorationsChanged = layoutChanged || widths != summaryWidths
        if decorationsChanged {
            summaryWidths = widths
            foldedExtents = foldedSubtrees(in: layout, board: board)
        }
        if layoutChanged || boardChanged {
            // Build enclosed frames first. Keep named, coincident ranges addressable after a structural edit.
            drawingOrder = board.boundaries.values.sorted { a, b in
                let lhs = a.members.first.flatMap { layout.nodes[$0]?.depth } ?? 0
                let rhs = b.members.first.flatMap { layout.nodes[$0]?.depth } ?? 0
                if lhs != rhs { return lhs > rhs }
                return a.members.count != b.members.count ? a.members.count < b.members.count : a.id < b.id
            }.map(\.id)
        }
        if decorationsChanged || boardChanged || drag != nil || wasDragging {
            updateFrames(board: board, layout: layout, drag: drag)
            snapshot = layout.snapshotID
            self.revision = revision
            wasDragging = drag != nil
        }
        var visible = Set<UUID>()
        for (id, entry) in entries where entry.geometry.bounds.intersects(query) {
            guard let group = board.boundaries[id] else { continue }
            visible.insert(id)
            let shape = layers[id] ?? BoundaryLayer()
            if layers[id] == nil {
                layers[id] = shape
                layer.addSublayer(shape.outline)
            }
            let inFocus = focused.map { focus in group.members.contains(where: focus.contains) } ?? true
            shape.update(
                entry.geometry, text: entry.title, selected: id == selected, focused: inFocus, scale: scale,
                backing: backing)
        }
        for id in Set(layers.keys).subtracting(visible) {
            layers.removeValue(forKey: id)?.outline.removeFromSuperlayer()
        }
    }

    private func updateFrames(board: MindMapBoard, layout: MapLayout, drag: MapDragPreview?) {
        let dragged = draggedSubtrees(drag, board: board, layout: layout)
        var nestedInTopic: [UUID: CGRect] = [:]
        var rangesStartingAt: [UUID: [(last: UUID, bounds: CGRect)]] = [:]
        var next: [UUID: Entry] = [:]
        bounds = .null
        for id in drawingOrder {
            guard let group = board.boundaries[id], let first = group.members.first, let last = group.members.last,
                layout.nodes[first] != nil
            else { continue }
            var content = CGRect.null
            var enclosed = CGRect.null
            var membership: Set<UUID>?
            for member in group.members {
                guard var frame = foldedExtents[member] ?? layout.nodes[member]?.subtreeBounds else { continue }
                if let drag, drag.movedIDs.contains(member) {
                    frame = frame.offsetBy(dx: drag.offset.width, dy: drag.offset.height)
                } else if let moved = dragged[member] {
                    frame = moved
                }
                content = content.union(frame)
                if let inner = nestedInTopic[member] { enclosed = enclosed.union(inner) }
                if let ranges = rangesStartingAt[member] {
                    if membership == nil { membership = Set(group.members) }
                    for range in ranges where membership?.contains(range.last) == true {
                        enclosed = enclosed.union(range.bounds)
                    }
                }
            }
            let outline = BoundaryGeometry.outline(around: content).union(enclosed)
            let entry: Entry
            if let old = entries[id], old.geometry.frame == outline, old.title == group.title {
                entry = old
            } else {
                entry = Entry(geometry: BoundaryGeometry(frame: outline, title: group.title), title: group.title)
            }
            next[id] = entry
            bounds = bounds.union(entry.geometry.bounds)
            guard drawingOrder.count > 1 else { continue }
            let gap = group.title.isEmpty ? CanvasStyle.boundaryNestingGap : CanvasStyle.boundaryTopPadding
            let envelope = entry.geometry.bounds.insetBy(dx: -CanvasStyle.boundaryNestingGap, dy: -gap)
            rangesStartingAt[first, default: []].append((last, envelope))
            var parent = group.parentID
            while let ancestor = parent {
                let existing = nestedInTopic[ancestor] ?? .null
                if existing.contains(envelope) { break }
                nestedInTopic[ancestor] = existing.union(envelope)
                parent = board.parents[ancestor]
            }
        }
        entries = next
    }

    private func foldedSubtrees(in layout: MapLayout, board: MindMapBoard) -> [UUID: CGRect] {
        var result: [UUID: CGRect] = [:]
        for id in layout.foldedIDs {
            guard let node = layout.nodes[id] else { continue }
            let badge =
                summaryWidths[id].map {
                    CanvasStyle.agentSummaryFrame(
                        for: node.frame, hiddenCount: node.descendantCount, width: $0, side: node.side)
                }
                ?? CanvasStyle.disclosureFrame(for: node.frame, hiddenCount: node.descendantCount, side: node.side)
            var parent: UUID? = id
            var extra = badge
            while let ancestor = parent, let original = result[ancestor] ?? layout.nodes[ancestor]?.subtreeBounds {
                if original.contains(extra) { break }
                extra = original.union(extra)
                result[ancestor] = extra
                parent = board.parents[ancestor]
            }
        }
        return result
    }

    // Only the ancestry of a dragged branch needs its subtree bounds recomputed.
    private func draggedSubtrees(_ drag: MapDragPreview?, board: MindMapBoard, layout: MapLayout) -> [UUID: CGRect] {
        guard let drag else { return [:] }
        var ancestors = Set<UUID>()
        var result: [UUID: CGRect] = [:]
        for id in drag.topLevelIDs {
            var parent = board.parents[id]
            while let next = parent, ancestors.insert(next).inserted { parent = board.parents[next] }
        }
        for id in ancestors.sorted(by: { (layout.nodes[$0]?.depth ?? 0) > (layout.nodes[$1]?.depth ?? 0) }) {
            guard let node = layout.nodes[id] else { continue }
            result[id] = node.children.reduce(node.frame) { rect, child in
                guard let original = foldedExtents[child] ?? layout.nodes[child]?.subtreeBounds else { return rect }
                if drag.movedIDs.contains(child) {
                    return rect.union(original.offsetBy(dx: drag.offset.width, dy: drag.offset.height))
                }
                return rect.union(result[child] ?? original)
            }
        }
        return result
    }
}

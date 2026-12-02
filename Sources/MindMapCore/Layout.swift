import CoreGraphics
import Foundation

public enum MapMetrics {
    public static let fontSize: CGFloat = 13
    public static let rootFontSize: CGFloat = 14
    public static let minimumNodeWidth: CGFloat = 96
    public static let maximumTextWidth: CGFloat = 220
    public static let minimumNodeHeight: CGFloat = 36
    public static let noteSize = CGSize(width: 192, height: 160)
    public static let resourceMinimumWidth: CGFloat = 204
    public static let resourceHeight: CGFloat = 52
    public static let resourceDetailHeight: CGFloat = 16
    public static let resourceIconSize: CGFloat = 28
    public static let resourceIconGap: CGFloat = 8
    public static let resourceIconInset = resourceIconSize + resourceIconGap
    public static let maximumTextHeight: CGFloat = 144
    public static let horizontalPadding: CGFloat = 12
    public static let cappedTextTrailingPadding: CGFloat = 20
    public static let verticalPadding: CGFloat = 8
    public static let horizontalGap: CGFloat = 64
    public static let verticalGap: CGFloat = 16
    public static let rootGap: CGFloat = 64

    public static func textTrailingPadding(at height: CGFloat) -> CGFloat {
        height >= maximumTextHeight + verticalPadding * 2 ? cappedTextTrailingPadding : horizontalPadding
    }
}

public struct PlacedNode: Sendable {
    public let id: UUID
    public let rootID: UUID
    public internal(set) var frame: CGRect
    public internal(set) var subtreeBounds: CGRect
    public let depth: Int
    public let children: [UUID]
    public let descendantCount: Int
    public internal(set) var side: BranchSide = .right
    public internal(set) var isTwoSidedRoot = false
}

public struct MapLayout: Sendable {
    /// Identifies one measured arrangement, including the positions of potential routing obstacles.
    public fileprivate(set) var snapshotID = UUID()
    public var nodes: [UUID: PlacedNode]
    public var orderedIDs: [UUID]
    public var roots: [RootPlacement]
    public var bounds: CGRect
    /// Visible folded topics with a descendant count drawn beyond their card.
    public var foldedIDs: [UUID] = []

    public static let empty = MapLayout(nodes: [:], orderedIDs: [], roots: [], bounds: .zero)

    /// Walks subtree bounds rather than scanning every node during pointer and camera updates.
    public func visibleNodes(in rect: CGRect, minimumSubtreeExtent: CGFloat = 0) -> [UUID] {
        var pending = roots.reversed().map(\.id)
        var result: [UUID] = []
        while let id = pending.popLast() {
            guard let node = nodes[id], node.subtreeBounds.intersects(rect) else { continue }
            if node.frame.intersects(rect) { result.append(id) }
            if max(node.subtreeBounds.width, node.subtreeBounds.height) >= minimumSubtreeExtent {
                pending.append(contentsOf: node.children.reversed())
            }
        }
        return result
    }

    public func hitTest(_ point: CGPoint, excluding excluded: Set<UUID> = []) -> UUID? {
        let rect = CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        return visibleNodes(in: rect).last { !excluded.contains($0) && nodes[$0]?.frame.contains(point) == true }
    }
}

extension MapNode {
    public func displayedChildren(expandedAncestors: Set<UUID>) -> [UUID] {
        isCollapsed && !expandedAncestors.contains(id) ? [] : children
    }
}

public enum TreeLayout {
    /// Iterative passes support very deep maps without recursive stack growth.
    public static func make(
        board: MindMapBoard, sizes: [UUID: CGSize], expandedAncestors: Set<UUID> = []
    ) -> MapLayout {
        // Include folded branches once per snapshot; pointer and camera updates reuse these totals.
        var allIDs: [UUID] = []
        var uncounted = board.roots.map(\.id)
        while let id = uncounted.popLast() {
            guard let node = board.nodes[id] else { continue }
            allIDs.append(id)
            uncounted.append(contentsOf: node.children)
        }
        var descendantCounts: [UUID: Int] = [:]
        for id in allIDs.reversed() {
            descendantCounts[id] = board.nodes[id]?.children.reduce(0) { $0 + 1 + (descendantCounts[$1] ?? 0) } ?? 0
        }

        var traversal: [(UUID, UUID, Int, BranchSide)] = []
        var pending = board.roots.reversed().map { ($0.id, $0.id, 0, BranchSide.right) }
        while let (id, root, depth, side) = pending.popLast() {
            guard let node = board.nodes[id] else { continue }
            traversal.append((id, root, depth, side))
            let children = node.displayedChildren(expandedAncestors: expandedAncestors)
            let config = depth == 0 && node.branchLayout?.style == .bothSides ? node.branchLayout : nil
            pending.append(contentsOf: children.reversed().map { ($0, root, depth + 1, config?.sides[$0] ?? side) })
        }

        let fallback = CGSize(width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight)
        var heights: [UUID: CGFloat] = [:]
        for (id, _, _, _) in traversal.reversed() {
            guard let node = board.nodes[id] else { continue }
            let children = node.displayedChildren(expandedAncestors: expandedAncestors)
            let total =
                children.reduce(CGFloat.zero) { $0 + (heights[$1] ?? fallback.height) }
                + CGFloat(max(0, children.count - 1)) * MapMetrics.verticalGap
            heights[id] = max((sizes[id] ?? fallback).height, total)
        }

        var frames: [UUID: CGRect] = [:]
        var treeRoots: [RootPlacement] = []
        var noteRoots: [RootPlacement] = []
        for root in board.roots {
            let size: CGSize
            if board.nodes[root.id]?.content.kind == .note {
                noteRoots.append(root)
                size = sizes[root.id] ?? MapMetrics.noteSize
            } else {
                treeRoots.append(root)
                size = sizes[root.id] ?? fallback
            }
            frames[root.id] = CGRect(origin: root.position, size: size)
        }
        for (id, _, depth, side) in traversal {
            guard let frame = frames[id], let node = board.nodes[id] else { continue }
            let children = node.displayedChildren(expandedAncestors: expandedAncestors)
            placeChildren(
                children, of: frame, toward: depth == 0 && node.branchLayout?.style == .bothSides ? nil : side,
                sideOfChild: { node.branchLayout?.sides[$0] ?? .right },
                size: { sizes[$0] ?? fallback }, span: { heights[$0] ?? fallback.height },
                place: { frames[$0] = $1 })
        }

        var placed: [UUID: PlacedNode] = [:]
        var foldedIDs: [UUID] = []
        for (id, root, depth, side) in traversal.reversed() {
            guard let frame = frames[id], let node = board.nodes[id] else { continue }
            let children = node.displayedChildren(expandedAncestors: expandedAncestors)
            if children.isEmpty && !node.children.isEmpty { foldedIDs.append(id) }
            var bounds = frame
            for child in children {
                if let subtree = placed[child]?.subtreeBounds { bounds = bounds.union(subtree) }
            }
            let split = depth == 0 && node.branchLayout?.style == .bothSides
            let leftOnly = split && !node.children.isEmpty && node.branchLayout?.sides.values.contains(.right) == false
            placed[id] = PlacedNode(
                id: id, rootID: root, frame: frame, subtreeBounds: bounds, depth: depth, children: children,
                descendantCount: descendantCounts[id] ?? 0, side: leftOnly ? .left : side, isTwoSidedRoot: split
            )
        }
        let bounds = board.roots.compactMap { placed[$0.id]?.subtreeBounds }.reduce(CGRect.null) { $0.union($1) }
        return MapLayout(
            nodes: placed, orderedIDs: traversal.map { $0.0 }, roots: treeRoots + noteRoots,
            bounds: bounds.isNull ? .zero : bounds, foldedIDs: foldedIDs
        )
    }

    /// Reuse the visible topology and move only the parts affected by one topic's new size.
    public static func resizing(
        _ id: UUID, to size: CGSize, in baseline: MapLayout, parents: [UUID: UUID]
    ) throws -> MapLayout {
        try Task.checkCancellation()
        guard let topic = baseline.nodes[id], topic.frame.size != size,
            let root = baseline.nodes[topic.rootID]
        else { return baseline }

        // A subtree's allocated height is the greater of its topic and its centered child stack.
        func childStackHeight(_ node: PlacedNode) -> CGFloat {
            guard let first = node.children.first.flatMap({ baseline.nodes[$0] }),
                let last = node.children.last.flatMap({ baseline.nodes[$0] })
            else { return 0 }
            return last.subtreeBounds.maxY - first.subtreeBounds.minY
        }

        var spans: [UUID: CGFloat] = [:]
        var pathChildren: [UUID: UUID] = [:]
        var path = [id]
        var childDelta: CGFloat = 0
        while let current = path.last, let node = baseline.nodes[current] {
            // The root's own span never feeds another parent. Its columns are positioned independently.
            let span =
                current == root.id
                ? node.subtreeBounds.height
                : max(current == id ? size.height : node.frame.height, childStackHeight(node) + childDelta)
            spans[current] = span
            childDelta = span - node.subtreeBounds.height
            guard let parent = parents[current], baseline.nodes[parent] != nil else { break }
            pathChildren[parent] = current
            path.append(parent)
        }

        func topicSize(_ idInTree: UUID) -> CGSize {
            idInTree == id ? size : baseline.nodes[idInTree]?.frame.size ?? .zero
        }
        var result = baseline
        result.snapshotID = UUID()
        var pending = [(root.id, CGRect(origin: root.frame.origin, size: topicSize(root.id)))]
        while let (current, frame) = pending.popLast(), var old = baseline.nodes[current] {
            try Task.checkCancellation()
            let dx = frame.minX - old.frame.minX
            let dy = frame.minY - old.frame.minY
            if spans[current] == nil {
                guard dx != 0 || dy != 0 else { continue }
                old.frame = frame
                old.subtreeBounds = old.subtreeBounds.offsetBy(dx: dx, dy: dy)
                result.nodes[current] = old
                for childID in old.children {
                    if let child = baseline.nodes[childID] {
                        pending.append((childID, child.frame.offsetBy(dx: dx, dy: dy)))
                    }
                }
                continue
            }

            let pathChild = pathChildren[current].flatMap { baseline.nodes[$0] }
            let spanDelta = pathChild.map { (spans[$0.id] ?? 0) - $0.subtreeBounds.height } ?? 0
            let previous = old.frame
            old.frame = frame
            old.subtreeBounds = frame
            result.nodes[current] = old
            if old.side.outerEdge(of: frame) != old.side.outerEdge(of: previous) || frame.midY != previous.midY
                || spanDelta != 0 || (old.isTwoSidedRoot && frame.width != previous.width)
            {
                placeChildren(
                    old.children, of: frame, toward: old.isTwoSidedRoot ? nil : old.side,
                    sideOfChild: { baseline.nodes[$0]?.side ?? .right }, size: topicSize,
                    span: { spans[$0] ?? baseline.nodes[$0]?.subtreeBounds.height ?? 0 },
                    place: { pending.append(($0, $1)) })
            } else if let child = pathChild {
                let childSize = topicSize(child.id)
                pending.append(
                    (
                        child.id,
                        CGRect(
                            x: child.side.childX(width: childSize.width, of: frame),
                            y: child.frame.midY - childSize.height / 2,
                            width: childSize.width, height: childSize.height)
                    ))
            }
        }

        for id in path {
            try Task.checkCancellation()
            guard var node = result.nodes[id] else { continue }
            let bounds = node.children.reduce(node.frame) { bounds, child in
                result.nodes[child].map { bounds.union($0.subtreeBounds) } ?? bounds
            }
            node.subtreeBounds = bounds
            result.nodes[id] = node
        }
        let bounds = result.roots.compactMap { result.nodes[$0.id]?.subtreeBounds }.reduce(CGRect.null) { $0.union($1) }
        result.bounds = bounds.isNull ? .zero : bounds
        return result
    }

    private static func placeChildren(
        _ children: [UUID], of parent: CGRect, toward direction: BranchSide?, sideOfChild: (UUID) -> BranchSide,
        size: (UUID) -> CGSize, span: (UUID) -> CGFloat, place: (UUID, CGRect) -> Void
    ) {
        guard !children.isEmpty else { return }
        func placeColumn(_ column: [UUID], on side: BranchSide) {
            let totalHeight =
                column.reduce(CGFloat.zero) { $0 + span($1) } + CGFloat(max(0, column.count - 1))
                * MapMetrics.verticalGap
            var y = parent.midY - totalHeight / 2
            for child in column {
                let size = size(child)
                let height = span(child)
                place(
                    child,
                    CGRect(
                        x: side.childX(width: size.width, of: parent), y: y + (height - size.height) / 2,
                        width: size.width, height: size.height))
                y += height + MapMetrics.verticalGap
            }
        }
        if let direction {
            placeColumn(children, on: direction)
        } else {
            placeColumn(children.filter { sideOfChild($0) == .left }, on: .left)
            placeColumn(children.filter { sideOfChild($0) == .right }, on: .right)
        }
    }
}

public struct MapCamera: Codable, Equatable, Sendable {
    public static let minimumScale: CGFloat = 0.000_001
    public static let maximumScale: CGFloat = 4
    public var scale: CGFloat
    public var translation: CGPoint

    public init(scale: CGFloat = 1, translation: CGPoint = .zero) {
        self.scale = scale
        self.translation = translation
    }

    public func viewPoint(_ world: CGPoint) -> CGPoint {
        CGPoint(x: world.x * scale + translation.x, y: world.y * scale + translation.y)
    }

    public func worldPoint(_ view: CGPoint) -> CGPoint {
        CGPoint(x: (view.x - translation.x) / scale, y: (view.y - translation.y) / scale)
    }

    public func worldRect(_ view: CGRect) -> CGRect {
        CGRect(origin: worldPoint(view.origin), size: CGSize(width: view.width / scale, height: view.height / scale))
    }

    public mutating func zoom(to value: CGFloat, around anchor: CGPoint) {
        let world = worldPoint(anchor)
        scale = min(Self.maximumScale, max(Self.minimumScale, value))
        translation = CGPoint(x: anchor.x - world.x * scale, y: anchor.y - world.y * scale)
    }

    public mutating func fit(_ content: CGRect, in viewport: CGRect, padding: CGFloat, maximumZoom: CGFloat = 1.5) {
        let available = viewport.insetBy(dx: padding, dy: padding)
        guard available.width > 0, available.height > 0, !content.isNull else { return }
        let target = min(available.width / max(content.width, 1), available.height / max(content.height, 1))
        scale = min(maximumZoom, max(Self.minimumScale, target))
        translation = CGPoint(x: viewport.midX - content.midX * scale, y: viewport.midY - content.midY * scale)
    }
}

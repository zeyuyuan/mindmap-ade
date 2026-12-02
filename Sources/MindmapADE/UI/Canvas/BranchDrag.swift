import CoreGraphics
import Foundation
import MindMapCore

struct BranchDrag {
    enum Target {
        case root
        case child(UUID)
        case sibling(UUID, after: Bool)
        case mainBranch(root: UUID, side: BranchSide, before: UUID?, line: CGRect)
        case invalid(ResourcePlacementProblem?)
    }

    /// Keep sorted drop slots for the duration of a drag. Pointer movement only searches one column.
    private struct SideDrop {
        let root: PlacedNode
        let group: Set<UUID>
        let moved: Set<UUID>
        let sourceSides: Set<BranchSide>
        let columns: [BranchSide: [PlacedNode]]
        let reach: CGFloat

        init?(branches: Set<UUID>, descendants: Set<UUID>, board: MindMapBoard, layout: MapLayout) {
            guard let first = branches.first, let parent = board.parents[first],
                let root = layout.nodes[parent], root.isTwoSidedRoot,
                branches.allSatisfy({ board.parents[$0] == parent })
            else { return nil }
            self.root = root
            let group = board.mainBranchesSharingBoundaries(with: branches, under: parent)
            self.group = group
            moved = group.subtracting(branches).reduce(into: descendants) { $0.formUnion(board.descendants(of: $1)) }
            sourceSides = Set(branches.compactMap { layout.nodes[$0]?.side })
            let children = root.children.compactMap { layout.nodes[$0] }
            columns = Dictionary(grouping: children.filter { !group.contains($0.id) }, by: \.side)
            reach = MapMetrics.horizontalGap + max(children.map(\.frame.width).max() ?? 0, MapMetrics.minimumNodeWidth)
        }

        func target(at point: CGPoint, hit: PlacedNode?) -> Target? {
            let side: BranchSide = point.x < root.frame.midX ? .left : .right
            guard sourceSides.count > 1 || !sourceSides.contains(side),
                abs(point.x - side.outerEdge(of: root.frame)) <= reach,
                point.y >= root.subtreeBounds.minY - MapMetrics.rootGap,
                point.y <= root.subtreeBounds.maxY + MapMetrics.rootGap
            else { return nil }
            if let hit, hit.id != root.id {
                guard hit.rootID == root.id, hit.depth == 1, hit.side == side,
                    !group.contains(hit.id)
                else { return nil }
                // The center of a card remains the explicit attach-as-child target.
                let relative = (point.y - hit.frame.minY) / hit.frame.height
                if (0.25...0.75).contains(relative) { return nil }
            }
            let column = columns[side] ?? []
            var lower = 0
            var upper = column.count
            while lower < upper {
                let index = lower + (upper - lower) / 2
                if column[index].frame.midY < point.y { lower = index + 1 } else { upper = index }
            }
            let next = lower < column.count ? column[lower] : nil
            let adjacent = next ?? column.last
            let x = adjacent?.frame.minX ?? side.childX(width: MapMetrics.minimumNodeWidth, of: root.frame)
            let y =
                next.map { $0.subtreeBounds.minY - MapMetrics.verticalGap / 2 }
                ?? column.last.map { $0.subtreeBounds.maxY + MapMetrics.verticalGap / 2 } ?? root.frame.midY
            let line = CGRect(x: x, y: y, width: adjacent?.frame.width ?? MapMetrics.minimumNodeWidth, height: 0)
            return .mainBranch(root: root.id, side: side, before: next?.id, line: line)
        }
    }

    let ids: Set<UUID>
    let rootIDs: Set<UUID>
    let noteIDs: Set<UUID>
    private let movedIDs: Set<UUID>
    private let sideDrop: SideDrop?
    private let resources: [UUID: BranchResources]
    var offset = CGSize.zero
    var target: Target?
    var didPan = false

    init?(selection: Set<UUID>, board: MindMapBoard, layout: MapLayout = .empty) {
        let branches = board.topLevelSelection(selection)
        guard !branches.isEmpty else { return nil }
        ids = Set(branches)
        noteIDs = ids.filter { board.nodes[$0]?.content.kind == .note }
        rootIDs = ids.intersection(board.roots.map(\.id))
        movedIDs = branches.reduce(into: Set<UUID>()) { $0.formUnion(board.descendants(of: $1)) }
        sideDrop = SideDrop(branches: ids, descendants: movedIDs, board: board, layout: layout)
        resources = board.resources(in: branches)
    }

    var preview: MapDragPreview {
        if case .mainBranch = target, let sideDrop {
            return MapDragPreview(topLevelIDs: sideDrop.group, rootIDs: [], movedIDs: sideDrop.moved, offset: offset)
        }
        return MapDragPreview(topLevelIDs: ids, rootIDs: rootIDs, movedIDs: movedIDs, offset: offset)
    }

    func target(at world: CGPoint, layout: MapLayout, board: MindMapBoard, scale: CGFloat) -> Target {
        if noteIDs == ids { return .root }
        let hit = layout.hitTest(world, excluding: ids)
        if let hit, movedIDs.contains(hit) { return .invalid(nil) }
        if let hit, board.nodes[hit]?.content.kind == .note { return validated(.root, under: nil, in: board) }
        if let target = sideDrop?.target(at: world, hit: hit.flatMap { layout.nodes[$0] }) { return target }
        guard
            let node = hit.flatMap({ layout.nodes[$0] })
                ?? nearbyNode(at: world, layout: layout, board: board, scale: scale)
        else {
            return validated(.root, under: nil, in: board)
        }
        let relativeY = (world.y - node.frame.minY) / node.frame.height
        let parent = board.parents[node.id]
        if (parent != nil || hit != nil) && (relativeY < 0.25 || relativeY > 0.75) {
            return validated(.sibling(node.id, after: relativeY > 0.75), under: parent, in: board)
        }
        return validated(.child(node.id), under: node.id, in: board)
    }

    private func nearbyNode(at world: CGPoint, layout: MapLayout, board: MindMapBoard, scale: CGFloat) -> PlacedNode? {
        // Keep the reach comfortable at regular zoom and local to the branch at overview zoom.
        let dx = min(CanvasStyle.dropHorizontalReach / scale, MapMetrics.horizontalGap / 2)
        let dy = min(CanvasStyle.dropVerticalReach / scale, MapMetrics.verticalGap)
        let query = CGRect(x: world.x - dx, y: world.y - dy, width: dx * 2, height: dy * 2)
        var nearest: PlacedNode?
        var nearestDistance = CGFloat.infinity
        for id in layout.visibleNodes(in: query).reversed() {
            guard !movedIDs.contains(id), let topic = board.nodes[id], topic.content.kind != .note,
                let node = layout.nodes[id]
            else { continue }
            let frame = node.frame
            let distance = hypot(
                max(frame.minX - world.x, world.x - frame.maxX, 0),
                max(frame.minY - world.y, world.y - frame.maxY, 0))
            guard distance < nearestDistance else { continue }
            nearest = node
            nearestDistance = distance
        }
        return nearest
    }

    private func validated(_ target: Target, under parent: UUID?, in board: MindMapBoard) -> Target {
        if let problem = board.resourceMoveProblem(for: resources, to: parent) {
            return .invalid(problem)
        }
        return target
    }

    func dropEdit(in board: MindMapBoard, positions: [UUID: CGPoint]) -> BoardEdit? {
        let branches = ids.subtracting(noteIDs)
        var edit: BoardEdit?
        switch target {
        case .root:
            // The last note in document order is the top sheet in an overlapping stack.
            return board.movingBranches(
                ids, to: nil, at: branches.isEmpty ? board.roots.count : nil, positions: positions)
        case .child(let parent):
            edit = board.movingBranches(branches, to: parent)
        case .sibling(let target, let after):
            guard board.nodes[target] != nil else { return nil }
            let parent = board.parents[target]
            let siblings = parent.flatMap { board.nodes[$0]?.children } ?? board.roots.map(\.id)
            let filtered = siblings.filter { !branches.contains($0) }
            guard let index = filtered.firstIndex(of: target) else { return nil }
            edit = board.movingBranches(
                branches, to: parent, at: index + (after ? 1 : 0), positions: positions,
                on: parent.flatMap { board.mainBranchSide(target, under: $0) })
        case .mainBranch(let root, let side, let before, _):
            return board.movingMainBranches(branches, under: root, to: side, before: before)
        case .invalid, nil:
            return nil
        }
        // When a mixed selection attaches to a tree, carry its loose notes by the same offset.
        guard !noteIDs.isEmpty else { return edit }
        var roots = edit?.roots ?? board.roots
        for index in roots.indices where noteIDs.contains(roots[index].id) {
            if let position = positions[roots[index].id] { roots[index].position = position }
        }
        guard roots != board.roots else { return edit }
        return BoardEdit(nodes: edit?.nodes ?? [], roots: roots)
    }
}

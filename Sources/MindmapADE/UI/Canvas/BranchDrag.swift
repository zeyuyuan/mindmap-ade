import CoreGraphics
import Foundation
import MindMapCore

struct BranchDrag {
    enum Target {
        case root
        case child(UUID)
        case sibling(UUID, after: Bool)
        case invalid(ResourcePlacementProblem?)
    }

    let ids: Set<UUID>
    let rootIDs: Set<UUID>
    let noteIDs: Set<UUID>
    private let movedIDs: Set<UUID>
    private let resources: [UUID: BranchResources]
    var offset = CGSize.zero
    var target: Target?
    var didPan = false

    init?(selection: Set<UUID>, board: MindMapBoard) {
        let branches = board.topLevelSelection(selection)
        guard !branches.isEmpty else { return nil }
        ids = Set(branches)
        noteIDs = ids.filter { board.nodes[$0]?.content.kind == .note }
        rootIDs = ids.intersection(board.roots.map(\.id))
        movedIDs = branches.reduce(into: Set<UUID>()) { $0.formUnion(board.descendants(of: $1)) }
        resources = board.resources(in: branches)
    }

    var preview: MapDragPreview {
        MapDragPreview(topLevelIDs: ids, rootIDs: rootIDs, movedIDs: movedIDs, offset: offset)
    }

    func target(at world: CGPoint, layout: MapLayout, board: MindMapBoard, scale: CGFloat) -> Target {
        if noteIDs == ids { return .root }
        let hit = layout.hitTest(world, excluding: ids)
        if let hit, movedIDs.contains(hit) { return .invalid(nil) }
        if let hit, board.nodes[hit]?.content.kind == .note { return validated(.root, under: nil, in: board) }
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
            edit = board.movingBranches(branches, to: parent, at: index + (after ? 1 : 0), positions: positions)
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

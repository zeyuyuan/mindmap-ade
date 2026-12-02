import Foundation
import Testing

@testable import MindMapCore

struct BranchLayoutTests {
    private let branches = (0..<5).map { MapNode(text: "Topic \($0)") }

    private func tree() -> (MindMapBoard, UUID) {
        let root = MapNode(text: "Roadmap", children: branches.map(\.id))
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: branches.map { .init(id: $0.id, node: $0) }))
        return (board, root.id)
    }

    @Test func measuredHeightsChooseSidesAndLaterEditsKeepExistingAssignments() throws {
        var (board, root) = tree()
        let ids = branches.map(\.id)
        let heights = Dictionary(uniqueKeysWithValues: zip(ids, [CGFloat(36), 200, 80, 36, 36]))
        let sizes = heights.mapValues { CGSize(width: 112, height: $0) }
        let extraRoot = try #require(
            board.inserting(text: "Second tree", parent: nil, position: CGPoint(x: 720, y: 410)))
        board.apply(extraRoot.edit)
        let child = try #require(board.inserting(text: "Nested", parent: ids[2]))
        board.apply(child.edit)
        let note = try #require(board.inserting(MapNode(content: .note), parent: nil))
        board.apply(note.edit)
        let original = board
        let baseline = TreeLayout.make(board: board, sizes: sizes)
        let inverse = board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)), branchHeights: heights)
        let config = try #require(board.nodes[root]?.branchLayout)
        #expect(ids.map { config.sides[$0] } == [.left, .right, .left, .left, .left])
        #expect(board.settingLayout(.bothSides, forRoot: ids[2]) == nil && board.layoutStyle(ofRoot: note.id) == nil)
        let split = TreeLayout.make(board: board, sizes: sizes)
        let center = try #require(split.nodes[root]?.frame)
        #expect(
            center == baseline.nodes[root]?.frame
                && split.nodes[extraRoot.id]?.frame == baseline.nodes[extraRoot.id]?.frame)
        let parent = try #require(split.nodes[ids[2]])
        let nested = try #require(split.nodes[child.id])
        #expect(parent.frame.maxX == center.minX - MapMetrics.horizontalGap)
        #expect(nested.frame.maxX == parent.frame.minX - MapMetrics.horizontalGap && nested.side == .left)
        #expect(split.hitTest(CGPoint(x: nested.frame.midX, y: nested.frame.midY)) == child.id)
        #expect(split.nodes[ids[1]]?.frame.midY == center.midY)
        let splitBoard = board
        board.apply(inverse)
        #expect(board == original)
        board = splitBoard
        board.apply(try #require(board.togglingCollapse(ids[2])))
        board.apply(try #require(board.replacingText(ids[0], with: "Renamed")))
        #expect(board.nodes[root]?.branchLayout == config)
        let added = try #require(board.inserting(text: "New", parent: root))
        board.apply(added.edit, branchHeights: heights)
        #expect(board.mainBranchSide(added.id, under: root) == .right)
        #expect(ids.allSatisfy { board.mainBranchSide($0, under: root) == config.sides[$0] })
        let pinned = try #require(board.nodes[root]?.branchLayout?.sides)
        board.apply(try #require(board.settingLayout(.right, forRoot: root)))
        #expect(TreeLayout.make(board: board, sizes: sizes).nodes.values.allSatisfy { $0.side == .right })
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)))
        #expect(board.nodes[root]?.branchLayout?.sides == pinned)
    }

    @Test func overlappingBoundariesTravelAsOneAndCopiesKeepTheirOwnDirections() throws {
        var (board, root) = tree()
        let ids = branches.map(\.id)
        for range in [ids[0...1], ids[1...2]] {
            let boundary = try #require(board.addingBoundary(around: Set(range))?.edit)
            board.apply(boundary)
        }
        let arrow = TopicRelationship(source: ids[0], target: ids[4])
        board.apply(BoardEdit(relationships: [.put(arrow)]))
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)))
        #expect(ids.map { board.mainBranchSide($0, under: root) } == [.right, .right, .right, .left, .left])
        let original = board
        let inverse = board.apply(
            try #require(board.movingMainBranches([ids[1]], under: root, to: .left, before: ids[3])))
        #expect(ids.allSatisfy { board.mainBranchSide($0, under: root) == .left })
        #expect(board.boundaries == original.boundaries && board.relationships[arrow.id] == arrow)
        let full = TreeLayout.make(board: board, sizes: [:])
        #expect(full.nodes[root]?.side == .left)
        board.apply(inverse)
        #expect(try board.validated() == original)
        let duplicate = try #require(try board.duplicatingBranches([root], rootPositions: [:]))
        board.apply(duplicate.edit)
        let copy = try #require(board.nodes[duplicate.ids[0]])
        #expect(copy.branchLayout?.style == .bothSides && Set(copy.children).isDisjoint(with: ids))
        let copiedSides = copy.children.map { copy.branchLayout?.sides[$0] }
        #expect(copiedSides == ids.map { board.mainBranchSide($0, under: root) })
        #expect(try board.validated().boundaries.count == 4)
        let archive = WorkspaceArchive(boards: [board])
        #expect(archive.schemaVersion == 18)
        #expect(
            try JSONDecoder().decode(WorkspaceArchive.self, from: JSONEncoder().encode(archive)).validated().boards == [
                board
            ])
        #expect(WorkspaceArchive(boards: [], deletedBoards: [.init(board: board, index: 0)]).schemaVersion == 18)
    }

    @Test func visualSiblingRangesSurviveSingleColumnAttachmentAndUndo() throws {
        var (board, root) = tree()
        let ids = branches.map(\.id)
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)))
        let boundary = try #require(board.addingBoundary(around: [ids[0], ids[2]]))
        board.apply(try #require(boundary.edit))
        #expect(board.addingBoundary(around: [ids[0], ids[1]]) == nil)
        let duplicate = try #require(try board.duplicatingBranches([ids[0], ids[2]], rootPositions: [:]))
        let removeCopies = board.apply(duplicate.edit)
        #expect(board.boundaries[boundary.id]?.members == [ids[0], ids[2]])
        #expect(board.boundaries.values.contains { $0.members == duplicate.ids })
        #expect(try board.validated().boundaries.count == 2)
        board.apply(removeCopies)
        let other = try #require(board.inserting(text: "Elsewhere", parent: nil))
        board.apply(other.edit)
        let original = board
        let right = board.apply(try #require(board.settingLayout(.right, forRoot: root)))
        #expect(board.boundaries[boundary.id]?.members == [ids[0], ids[2]])
        board.apply(right)
        #expect(board == original)
        let detach = board.apply(try #require(board.moving(root, to: other.id)))
        #expect(board.layoutStyle(ofRoot: root) == nil && board.boundaries == original.boundaries)
        #expect(try board.validated().nodes[root]?.children.prefix(2) == [ids[0], ids[2]])
        board.apply(detach)
        #expect(try board.validated() == original)
    }

    @Test func copyingNestedTwoSidedTreesCarriesEveryBoundaryMember() throws {
        var (board, inner) = tree()
        let members = Array(branches.prefix(2).map(\.id))
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: inner)))
        let outer = try #require(board.inserting(text: "Outer", parent: nil))
        board.apply(outer.edit)
        board.apply(try #require(board.moving(inner, to: outer.id)))
        let group = try #require(board.addingBoundary(around: Set(members)))
        board.apply(try #require(group.edit))
        let forest = try #require(board.copiedBranches([inner]))
        #expect(try forest.validated().boundaries[group.id]?.members == members)
        let other = MindMapBoard()
        var destination = other
        destination.apply(try other.receivingBranches(forest, from: board, under: nil, rootPositions: [:]).edit)
        #expect(try destination.validated().boundaries[group.id]?.members == members)
        let duplicate = try #require(try board.duplicatingBranches([inner], rootPositions: [:]))
        let original = board
        let undo = board.apply(duplicate.edit)
        let copy = try #require(board.boundaries.values.first { $0.parentID == duplicate.ids.first })
        #expect(copy.members.map { board.nodes[$0]?.text } == members.map { board.nodes[$0]?.text })
        board.apply(undo)
        #expect(try board.validated() == original)
    }

    @Test func duplicateAndUndoInOneColumnPreservesInactiveSides() throws {
        var (board, root) = tree()
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)))
        let assigned = try #require(board.nodes[root]?.branchLayout?.sides)
        board.apply(try #require(board.settingLayout(.right, forRoot: root)))
        let group = try #require(board.addingBoundary(around: Set(branches.prefix(2).map(\.id))))
        board.apply(try #require(group.edit))
        let before = board
        let duplicate = try #require(try board.duplicatingBranches([branches[2].id], rootPositions: [:]))
        let undo = board.apply(duplicate.edit)
        board.apply(undo)
        #expect(board == before)
        board.apply(try #require(board.removingBoundary(group.id)))
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root)))
        #expect(board.nodes[root]?.branchLayout?.sides == assigned)
    }
}

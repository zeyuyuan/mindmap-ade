import CoreGraphics
import Foundation
import Testing

@testable import MindMapCore

@Test func stickyNotesStayOnTheCanvasThroughLayoutPasteAndArchiveRecovery() throws {
    let note = MapNode(text: "Check Friday\n周五复查", content: .note)
    var board = MindMapBoard(root: note)
    let topic = try #require(board.inserting(text: "Release", parent: nil))
    board.apply(topic.edit)
    let child = try #require(board.inserting(text: "Verify", parent: topic.id))
    board.apply(child.edit)
    #expect(board.inserting(MapNode(content: .note), parent: topic.id) == nil)
    #expect(board.inserting(text: "Child", parent: note.id) == nil)
    #expect(board.moving(note.id, to: topic.id) == nil)
    #expect(board.moving(child.id, to: note.id) == nil)
    #expect(board.insertingParent(MapNode(), above: note.id) == nil)
    #expect(board.groupingBranches([note.id, child.id]) == nil)

    let layout = TreeLayout.make(board: board, sizes: [:])
    #expect(layout.nodes[note.id]?.frame.size == MapMetrics.noteSize)
    #expect(layout.hitTest(CGPoint(x: 20, y: 12)) == note.id)
    let forest = try #require(board.copiedBranches([note.id, child.id]))
    let position = CGPoint(x: -320, y: 72)
    let paste = try board.pastingBranches(forest, under: topic.id, rootPositions: [note.id: position])
    let original = board
    let inverse = board.apply(paste.edit)
    let newNote = try #require(paste.ids.first { board.nodes[$0]?.content.kind == .note })
    let newChild = try #require(paste.ids.first { board.nodes[$0]?.content.kind == .text })
    #expect(board.roots.last == RootPlacement(id: newNote, position: position))
    #expect(board.parents[newChild] == topic.id)
    #expect(board.nodes[newNote]?.text == note.text)
    board.apply(inverse)
    #expect(board == original)

    board.apply(try #require(board.movingRoot(note.id, to: position)))
    board.apply(try #require(board.togglingCollapse(topic.id)))
    #expect(TreeLayout.make(board: board, sizes: [:]).nodes[note.id]?.frame.origin == position)
    let archive = WorkspaceArchive(boards: [], deletedBoards: [DeletedBoardRecord(board: board, index: 0)])
    let restored = try JSONDecoder().decode(WorkspaceArchive.self, from: JSONEncoder().encode(archive)).validated()
    #expect(restored.schemaVersion == 11)
    #expect(restored.deletedBoards?.first?.board == board)
}

@Test func movingOneBranchAndMovingASelectionClearAnEmptyParentsFold() throws {
    var board = MindMapBoard()
    let root = board.roots[0].id
    let child = try #require(board.inserting(text: "Child", parent: root))
    board.apply(child.edit)
    board.apply(try #require(board.togglingCollapse(root)))
    let position = CGPoint(x: 20, y: 180)
    var single = board
    let inverse = single.apply(try #require(board.moving(child.id, to: nil, position: position)))
    var grouped = board
    grouped.apply(try #require(board.movingBranches([child.id], to: nil, positions: [child.id: position])))
    #expect(single == grouped)
    #expect(single.nodes[root]?.isCollapsed == false)
    single.apply(inverse)
    #expect(single == board)
}

@Test func movingMultipleRootsPreservesTheirSpacingAndHasOneInverse() throws {
    var board = MindMapBoard()
    let first = board.roots[0].id
    let second = try #require(board.inserting(parent: nil, position: CGPoint(x: 20, y: 180)))
    board.apply(second.edit)
    let before = board
    let edit = try #require(
        board.movingBranches(
            [first, second.id], to: nil,
            positions: [
                first: CGPoint(x: 40, y: 25), second.id: CGPoint(x: 60, y: 205),
            ]))
    let inverse = board.apply(edit)
    #expect(board.roots.map(\.id) == before.roots.map(\.id))
    #expect(board.roots[1].position.y - board.roots[0].position.y == 180)
    #expect(board.roots[1].position.x - board.roots[0].position.x == 20)
    board.apply(inverse)
    #expect(board == before)
}

@Test func groupedBranchesPreserveOrderAndMoveSelectedDescendantsOnlyOnce() throws {
    var board = MindMapBoard()
    let root = board.roots[0].id
    let a = try #require(board.inserting(text: "A", parent: root))
    board.apply(a.edit)
    let b = try #require(board.inserting(text: "B", parent: root))
    board.apply(b.edit)
    let child = try #require(board.inserting(text: "Child", parent: a.id))
    board.apply(child.edit)
    let target = try #require(board.inserting(parent: nil, position: CGPoint(x: 0, y: 300)))
    board.apply(target.edit)
    #expect(board.topLevelSelection([b.id, child.id, a.id]) == [a.id, b.id])
    let original = board
    let undo = board.apply(try #require(board.movingBranches([b.id, a.id, child.id], to: target.id)))
    #expect(board.nodes[target.id]?.children == [a.id, b.id])
    #expect(board.parents[child.id] == a.id)
    #expect(board.nodes[root]?.children.isEmpty == true)
    _ = try board.validated()
    board.apply(undo)
    #expect(board == original)
    #expect(board.movingBranches([a.id, b.id], to: child.id) == nil)

    board.apply(try #require(board.movingBranches([b.id], to: root, at: 0)))
    #expect(board.nodes[root]?.children == [b.id, a.id])
    let decoded = try JSONDecoder().decode(MindMapBoard.self, from: JSONEncoder().encode(board))
    #expect(decoded.parents == board.parents)
    #expect(decoded == board)
}

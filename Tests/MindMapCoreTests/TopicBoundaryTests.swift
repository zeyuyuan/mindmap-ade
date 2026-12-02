import Foundation
import Testing

@testable import MindMapCore

struct TopicBoundaryTests {
    @Test func groupsFollowTheirSiblingRangeAndUndoStructuralChanges() throws {
        let root = MapNode(text: "Account")
        var board = MindMapBoard(root: root)
        func add(_ name: String, to parent: UUID, after sibling: UUID? = nil) throws -> UUID {
            let value = try #require(board.inserting(text: name, parent: parent, after: sibling))
            board.apply(value.edit)
            return value.id
        }
        let a = try add("Login", to: root.id)
        let b = try add("Register", to: root.id)
        let c = try add("Recovery", to: root.id)
        let leaf = try add("Passkey", to: a)
        #expect(board.addingBoundary(around: [a, c]) == nil)
        #expect(board.addingBoundary(around: [b, leaf]) == nil)
        let note = try #require(board.inserting(MapNode(content: .note), parent: nil))
        board.apply(note.edit)
        #expect(board.addingBoundary(around: [note.id]) == nil)
        let before = board
        let result = try #require(board.addingBoundary(around: [b, a]))
        board.apply(try #require(result.edit))
        let id = result.id
        #expect(board.boundaries[id]?.members == [a, b])
        #expect(board.boundaries[id]?.title == "" && board.nodes == before.nodes && board.roots == before.roots)
        let duplicate = try #require(board.addingBoundary(around: [a, b]))
        #expect(duplicate.id == id && duplicate.edit == nil)
        board.apply(try #require(board.titlingBoundary(id, with: "  Launch scope  ")))
        let old = board
        let extra = try #require(board.inserting(text: "Verification", parent: root.id, after: a))
        let undoInsert = board.apply(extra.edit)
        #expect(board.boundaries[id]?.members == [a, extra.id, b])
        board.apply(undoInsert)
        #expect(board == old)
        let undoMoveOne = board.apply(try #require(board.moving(a, to: c)))
        #expect(board.boundaries[id]?.members == [b] && board.boundaries[id]?.parentID == root.id)
        board.apply(undoMoveOne)
        #expect(board == old)
        let undoMoveBoth = board.apply(try #require(board.movingBranches([a, b], to: c)))
        #expect(board.boundaries[id]?.parentID == c && board.boundaries[id]?.members == [a, b])
        board.apply(undoMoveBoth)
        #expect(board == old)
        let undoDelete = board.apply(try #require(board.deleting([a, b])))
        #expect(board.boundaries.isEmpty)
        board.apply(undoDelete)
        #expect(try board.validated() == old)
        let undoGroupOnly = board.apply(try #require(board.removingBoundary(id)))
        #expect(board.boundaries.isEmpty && board.nodes == old.nodes)
        board.apply(undoGroupOnly)
        #expect(board == old)
    }

    @Test func convertingABoundedRootToAStickyNoteAndUndoingKeepsTheBoardValid() throws {
        var root = MapNode(text: "Topic")
        var board = MindMapBoard(root: root)
        let boundary = try #require(board.addingBoundary(around: [root.id]))
        board.apply(try #require(boundary.edit))
        let before = board
        root.content = .note
        let restore = board.apply(BoardEdit(nodes: [.init(id: root.id, node: root)]))
        #expect(try board.validated().boundaries.isEmpty)
        board.apply(restore)
        #expect(try board.validated() == before)
    }

    @Test func copyPasteRemapsCompleteBoundariesAndArchivesValidateTheirRanges() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        let a = try #require(board.inserting(text: "One", parent: root))
        board.apply(a.edit)
        let b = try #require(board.inserting(text: "Two", parent: root))
        board.apply(b.edit)
        let added = try #require(board.addingBoundary(around: [a.id, b.id]))
        board.apply(try #require(added.edit))
        board.apply(try #require(board.titlingBoundary(added.id, with: "Scope")))
        let encoder = JSONEncoder()
        func archive(_ board: MindMapBoard) throws -> WorkspaceArchive {
            try JSONDecoder().decode(WorkspaceArchive.self, from: encoder.encode(WorkspaceArchive(boards: [board])))
                .validated()
        }
        let stored = try archive(board)
        #expect(stored.schemaVersion == 17 && stored.boards == [board])
        #expect(
            WorkspaceArchive(boards: [MindMapBoard()], deletedBoards: [.init(board: board, index: 0)]).schemaVersion
                == 17)
        #expect(board.copiedBranches([a.id])?.boundaries.isEmpty == true)
        let pair = try #require(board.copiedBranches([a.id, b.id]))
        #expect(pair.boundaries[added.id]?.parentID == nil && pair.boundaries[added.id]?.members == [a.id, b.id])
        let copy = try board.pastingBranches(pair, under: b.id)
        let undo = board.apply(copy.edit)
        let pasted = try #require(board.boundaries.values.first { $0.id != added.id })
        #expect(pasted.members == copy.ids && pasted.parentID == b.id && pasted.title == "Scope")
        #expect(Set(pasted.members).isDisjoint(with: [a.id, b.id]))
        #expect(try archive(board).boards == [board])
        board.apply(undo)
        #expect(board == stored.boards[0])
        var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(board)) as? [String: Any])
        let group = try #require((object["boundaries"] as? [[String: Any]])?.first)
        for invalid in [
            [], [UUID().uuidString], [b.id.uuidString, a.id.uuidString], [a.id.uuidString, a.id.uuidString],
        ] {
            object["boundaries"] = [group.merging(["members": invalid]) { _, replacement in replacement }]
            let decoded = try JSONDecoder().decode(
                MindMapBoard.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(throws: BoardValidationError.invalidStructure) { try decoded.validated() }
        }
        board.apply(try #require(board.removingBoundary(added.id)))
        #expect(try archive(board).schemaVersion == 9)
    }
}

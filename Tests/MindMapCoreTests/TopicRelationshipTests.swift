import Foundation
import Testing

@testable import MindMapCore

struct TopicRelationshipTests {
    @Test func replayingAnEditCannotRestoreAnArrowWithoutItsEndpoint() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        let child = try #require(board.inserting(text: "Transient topic", parent: root))
        board.apply(child.edit)
        let link = try #require(board.connecting(root, to: child.id))
        board.apply(link.edit)
        let restore = board.apply(try #require(board.removingRelationship(link.id)))
        board.apply(try #require(board.deleting([child.id])))
        board.apply(restore)
        #expect(board.relationships.isEmpty)
        #expect(try board.validated().nodes.count == 1)
    }

    @Test func edgesSurviveReparentingAndRestoreWithDeletedSubtrees() throws {
        let root = MapNode(text: "Release")
        var board = MindMapBoard(root: root)
        func add(_ title: String, under parent: UUID?) throws -> UUID {
            let result = try #require(board.inserting(text: title, parent: parent))
            board.apply(result.edit)
            return result.id
        }
        let app = try add("App", under: root.id)
        let signIn = try add("Sign in", under: app)
        let api = try add("API", under: root.id)
        let second = try add("Tests", under: root.id)
        let connection = try #require(board.connecting(signIn, to: api))
        board.apply(connection.edit)
        #expect(board.connecting(api, to: signIn) == nil)
        #expect(board.connecting(signIn, to: signIn) == nil)
        #expect(board.connecting(UUID(), to: signIn) == nil)
        let note = try #require(board.inserting(MapNode(content: .note), parent: nil))
        board.apply(note.edit)
        #expect(board.connecting(note.id, to: api) == nil)
        board.apply(try #require(board.labelingRelationship(connection.id, with: "  See also  ")))
        let other = try #require(board.connecting(api, to: second))
        board.apply(other.edit)
        let bend = CGSize(width: 56, height: -30)
        board.apply(try #require(board.bendingRelationship(connection.id, to: bend)))
        let linked = board
        let reverse = board.apply(try #require(board.reversingRelationship(connection.id)))
        #expect(board.relationships[connection.id]?.target == signIn)
        board.apply(reverse)
        #expect(board == linked)
        board.apply(try #require(board.moving(app, to: nil, position: CGPoint(x: 700, y: 200))))
        #expect(board.relationships == linked.relationships)
        let moved = board
        let restore = board.apply(try #require(board.deleting([app])))
        #expect(board.relationships.count == 1 && board.relationships[other.id] != nil)
        board.apply(restore)
        #expect(board == moved)
        #expect(try board.validated() == moved)
        let forest = try #require(board.copiedBranches([app, api]))
        #expect(forest.relationships.count == 1 && forest.relationships[connection.id]?.label == "See also")
        var destination = MindMapBoard()
        let pasted = try destination.pastingBranches(forest, under: destination.roots[0].id)
        let inverse = destination.apply(pasted.edit)
        let copy = try #require(destination.relationships.values.first)
        #expect(copy.bend == bend)
        #expect(copy.id != connection.id && copy.source != signIn && copy.target != api)
        #expect(destination.nodes[copy.source]?.text == "Sign in" && destination.nodes[copy.target]?.text == "API")
        #expect(try destination.validated().relationships.count == 1)
        destination.apply(inverse)
        #expect(destination.relationships.isEmpty)
    }

    @Test func archivesVersionAndValidateRelationshipsIncludingDeletedBoards() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        let child = try #require(board.inserting(text: "Reference", parent: root))
        board.apply(child.edit)
        let plain = WorkspaceArchive(boards: [board])
        #expect(plain.schemaVersion == 9)
        let json = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(WorkspaceArchive.self, from: json.encode(plain)).validated().boards == [board])
        let link = try #require(board.connecting(root, to: child.id))
        board.apply(link.edit)
        let archive = WorkspaceArchive(boards: [board])
        #expect(archive.schemaVersion == 15)
        #expect(try decoder.decode(WorkspaceArchive.self, from: json.encode(archive)).validated().boards == [board])
        let deleted = WorkspaceArchive(boards: [MindMapBoard()], deletedBoards: [.init(board: board, index: 0)])
        #expect(deleted.schemaVersion == 15)
        #expect(
            try decoder.decode(WorkspaceArchive.self, from: json.encode(deleted)).validated().deletedBoards?.first?
                .board == board)
        let bend = CGSize(width: 0, height: -52)
        let undo = board.apply(try #require(board.bendingRelationship(link.id, to: bend)))
        #expect(board.bendingRelationship(link.id, to: bend) == nil)
        #expect(board.bendingRelationship(link.id, to: CGSize(width: CGFloat.infinity, height: 0)) == nil)
        let manual = WorkspaceArchive(boards: [board])
        #expect(manual.schemaVersion == 16)
        #expect(try decoder.decode(WorkspaceArchive.self, from: json.encode(manual)).validated().boards == [board])
        #expect(WorkspaceArchive(boards: [], deletedBoards: [.init(board: board, index: 0)]).schemaVersion == 16)
        board.apply(undo)
        #expect(WorkspaceArchive(boards: [board]).schemaVersion == 15)
        var data = try #require(JSONSerialization.jsonObject(with: json.encode(board)) as? [String: Any])
        let arrow = try #require((data["relationships"] as? [[String: Any]])?.first)
        for invalid in [["target": UUID().uuidString], ["target": root.uuidString]] {
            data["relationships"] = [arrow.merging(invalid) { _, replacement in replacement }]
            let corrupt = try decoder.decode(MindMapBoard.self, from: JSONSerialization.data(withJSONObject: data))
            #expect(throws: BoardValidationError.invalidStructure) { try corrupt.validated() }
        }
        data["relationships"] = [arrow, arrow]
        let duplicateData = try JSONSerialization.data(withJSONObject: data)
        #expect(throws: BoardValidationError.invalidStructure) {
            try decoder.decode(MindMapBoard.self, from: duplicateData)
        }
    }
}

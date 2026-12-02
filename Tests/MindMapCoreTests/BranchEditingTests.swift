import Foundation
import Testing

@testable import MindMapCore

struct BranchEditingTests {
    @Test func duplicateKeepsSiblingRunsHiddenChildrenAndInternalAnnotations() throws {
        let hidden = MapNode(text: "Hidden")
        var a = MapNode(text: "A", children: [hidden.id], isCollapsed: true)
        a.markers.priority = .p1
        let b = MapNode(text: "B")
        let gap = MapNode(text: "Gap")
        let c = MapNode(text: "C")
        let separate = MapNode(text: "Elsewhere", children: [c.id])
        let root = MapNode(children: [a.id, b.id, gap.id, separate.id])
        var board = MindMapBoard(root: root)
        let arrow = TopicRelationship(
            source: hidden.id, target: c.id, label: "Link", bend: .init(width: 12, height: 20))
        let external = TopicRelationship(source: a.id, target: gap.id)
        let boundary = TopicBoundary(parentID: root.id, members: [a.id, b.id], title: "Group")
        board.apply(
            BoardEdit(
                nodes: [a, b, gap, separate, c, hidden].map { .init(id: $0.id, node: $0) },
                relationships: [.put(arrow), .put(external)], boundaries: [.put(boundary)]))
        let original = board
        let copy = try #require(try board.duplicatingBranches([a.id, b.id, c.id, hidden.id], rootPositions: [:]))
        let undo = board.apply(copy.edit)
        let ids = copy.ids
        try #require(ids.count == 3)
        #expect(board.nodes[root.id]?.children == [a.id, b.id, ids[0], ids[1], gap.id, separate.id])
        #expect(board.nodes[separate.id]?.children == [c.id, ids[2]])
        let clone = try #require(board.nodes[ids[0]])
        let leaf = try #require(clone.children.first)
        #expect(leaf != hidden.id && clone.markers == a.markers && clone.isCollapsed)
        #expect(board.relationships.count == 3 && board.relationship(between: leaf, and: ids[2])?.bend == arrow.bend)
        #expect(board.boundaries[boundary.id] == boundary)
        #expect(
            board.boundaries.values.contains {
                $0.id != boundary.id && $0.members == Array(ids.prefix(2)) && $0.parentID == root.id
            })
        _ = try board.validated()
        board.apply(undo)
        #expect(board == original)
    }

    @Test func deletingJustATopicSplicesChildrenAndPreservesTheirEdgesAndOrder() throws {
        let first = MapNode(text: "Email")
        let second = MapNode(text: "Passkey")
        let wrapper = MapNode(text: "Methods", children: [first.id, second.id], isCollapsed: true)
        let before = MapNode(text: "Before")
        let after = MapNode(text: "After")
        let root = MapNode(children: [before.id, wrapper.id, after.id])
        let surviving = TopicRelationship(source: first.id, target: after.id)
        let removed = TopicRelationship(source: wrapper.id, target: before.id)
        let group = TopicBoundary(parentID: wrapper.id, members: [first.id, second.id])
        var board = MindMapBoard(root: root)
        board.apply(
            BoardEdit(
                nodes: [before, wrapper, after, first, second].map { .init(id: $0.id, node: $0) },
                relationships: [.put(surviving), .put(removed)], boundaries: [.put(group)]))
        let original = board
        let undo = board.apply(
            try #require(
                try board.deletingTopicKeepingChildren(wrapper.id) { _, _ in
                    Issue.record("Nested topics do not require new root positions")
                    return [:]
                }))
        #expect(board.nodes[root.id]?.children == [before.id, first.id, second.id, after.id])
        #expect(board.nodes[wrapper.id] == nil && board.nodes[first.id] == first)
        #expect(board.relationships == [surviving.id: surviving] && board.boundaries[group.id]?.parentID == root.id)
        _ = try board.validated()
        board.apply(undo)
        #expect(board == original)
        let positions = [
            before.id: CGPoint(x: -10, y: 12), wrapper.id: CGPoint(x: -10, y: 160), after.id: CGPoint(x: -10, y: 450),
        ]
        let rootUndo = board.apply(
            try #require(
                try board.deletingTopicKeepingChildren(root.id) { ids, origin in
                    #expect(origin == .zero && ids == root.children)
                    return positions
                }))
        #expect(board.roots == root.children.map { RootPlacement(id: $0, position: positions[$0]!) })
        _ = try board.validated()
        board.apply(rootUndo)
        #expect(board == original)
    }

    @Test func resourceValidationPreventsDeletingTheOnlyOwningProject() throws {
        var project = ProjectTopic()
        project.location = ProjectLocation(directory: "/repo", gitCommonDirectory: "/repo/.git")
        let worktree = MapNode(content: .worktree(WorktreeTopic()))
        let root = MapNode(children: [worktree.id], content: .project(project))
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [.init(id: worktree.id, node: worktree)]))
        #expect(throws: ResourcePlacementProblem.missingGitProject) {
            try board.deletingTopicKeepingChildren(root.id) { _, _ in [:] }
        }
        #expect(board.parents[worktree.id] == root.id)
    }

    @Test func levelCommandsCrossAllRootsStopAtTheRequestedDepthAndUndoExactly() throws {
        let leaf = MapNode(text: "L4")
        let third = MapNode(text: "L3", children: [leaf.id], isCollapsed: true)
        let second = MapNode(text: "L2", children: [third.id])
        let root = MapNode(children: [second.id], isCollapsed: true)
        let otherChild = MapNode(text: "Other branch")
        let other = MapNode(children: [otherChild.id], isCollapsed: true)
        let note = MapNode(content: .note)
        var board = MindMapBoard(root: root)
        board.apply(
            BoardEdit(
                nodes: [second, third, leaf, other, otherChild, note].map { .init(id: $0.id, node: $0) },
                roots: [root, other, note].map { .init(id: $0.id) }))
        let original = board
        #expect(board.showingLevels(0) == nil)
        let inverse = board.apply(try #require(board.showingLevels(2)))
        let visible = Set(TreeLayout.make(board: board, sizes: [:]).nodes.keys)
        #expect(visible == [root.id, second.id, other.id, otherChild.id, note.id])
        #expect(board.nodes[third.id]?.isCollapsed == true && board.showingLevels(2) == nil)
        let folded = board
        let one = board.apply(try #require(board.showingLevels(1)))
        #expect(Set(TreeLayout.make(board: board, sizes: [:]).nodes.keys) == [root.id, other.id, note.id])
        let open = board.apply(try #require(board.showingLevels(nil, in: [root.id, second.id])))
        #expect(board.nodes[other.id]?.isCollapsed == true && board.nodes[third.id]?.isCollapsed == false)
        board.apply(open)
        board.apply(one)
        #expect(board == folded)
        let all = board.apply(try #require(board.showingLevels(nil)))
        #expect(
            TreeLayout.make(board: board, sizes: [:]).nodes.count == board.nodes.count
                && board.showingLevels(nil) == nil)
        board.apply(all)
        board.apply(inverse)
        #expect(board == original)
    }
}

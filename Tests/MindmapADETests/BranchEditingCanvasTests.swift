import AppKit
import Testing

@testable import MindMapCore
@testable import MindmapADE

@Suite(.serialized)
@MainActor
struct BranchEditingCanvasTests {
    private struct Sample {
        let root: MapNode
        let branch: MapNode
        let leaf = MapNode(text: "Email link")
        let target = MapNode(text: "Release")
        let arrow: TopicRelationship
        var board: MindMapBoard

        init() {
            branch = MapNode(text: "Sign in", children: [leaf.id])
            root = MapNode(text: "Plan", children: [branch.id, target.id])
            arrow = TopicRelationship(source: leaf.id, target: target.id, label: "Review")
            board = MindMapBoard(root: root)
            board.apply(
                BoardEdit(
                    nodes: [branch, leaf, target].map { .init(id: $0.id, node: $0) }, relationships: [.put(arrow)]))
        }
    }

    @Test func cutUsesLiveBranchesRejectsCyclesAndPreservesExternalArrowsInOneUndo() async throws {
        let sample = Sample()
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: sample.board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        canvas.view.jumpToTopic(sample.branch.id)
        canvas.view.copyBranches(to: clipboard, forCut: true)
        #expect(workspace.branchCut?.topics == [sample.branch.id, sample.leaf.id] && !session.canUndo)
        #expect(clipboard.string(forType: .string) == "Sign in\n\tEmail link")
        canvas.view.jumpToTopic(sample.leaf.id)
        canvas.view.pasteBranches(from: clipboard)
        #expect(session.board == sample.board && workspace.branchCut != nil)
        session.apply(session.board.replacingText(sample.leaf.id, with: "Passkey"), named: "Edit Topic")
        let beforeMove = session.board
        canvas.view.jumpToTopic(sample.target.id)
        canvas.view.pasteBranches(from: clipboard)
        #expect(session.board.parents[sample.branch.id] == sample.target.id && workspace.branchCut == nil)
        #expect(
            session.board.nodes[sample.leaf.id]?.text == "Passkey"
                && session.board.relationships[sample.arrow.id] == sample.arrow)
        #expect(canvas.view.selected == [sample.branch.id] && session.undoTitle == "Undo Move Branches")
        canvas.view.undoCommand()
        #expect(session.board == beforeMove && session.undoTitle == "Undo Edit Topic")
        canvas.view.redoCommand()
        canvas.view.jumpToTopic(sample.target.id)
        canvas.view.pasteBranches(from: clipboard)
        #expect(session.board.nodes.count == sample.board.nodes.count + 2)
        #expect(canvas.view.selected != [sample.branch.id])
    }

    @Test func escapeAndReplacedClipboardCancelAMoveWithoutDeletingSource() async throws {
        let sample = Sample()
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: sample.board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        canvas.view.jumpToTopic(sample.branch.id)
        canvas.view.copyBranches(to: clipboard, forCut: true)
        let escape = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: canvas.window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        canvas.view.keyDown(with: escape)
        #expect(workspace.branchCut == nil && session.board == sample.board && !session.canUndo)
        canvas.view.copyBranches(to: clipboard, forCut: true)
        clipboard.clearContents()
        clipboard.setString("New text", forType: .string)
        canvas.view.jumpToTopic(sample.target.id)
        canvas.view.pasteBranches(from: clipboard)
        #expect(workspace.branchCut == nil && session.board.parents[sample.branch.id] == sample.root.id)
        #expect(canvas.view.selected.first.flatMap { session.board.nodes[$0]?.text } == "New text")
        session.undo()
        #expect(session.board == sample.board)
    }

    @Test func crossBoardCutCanUndoFromEitherWindowAndRejectsPartialReplay() async throws {
        let sample = Sample()
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: sample.board))
        await workspace.loadIfNeeded()
        let source = try #require(workspace.boards.first)
        let target = try #require(workspace.board(workspace.createBoard()))
        let originalTarget = target.board
        let canvas = CanvasFixture(workspace: workspace, session: source)
        defer { canvas.close() }
        let other = CanvasFixture(workspace: workspace, session: target)
        defer { other.close() }
        try await canvas.ready()
        try await other.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        canvas.view.jumpToTopic(sample.branch.id)
        canvas.view.copyBranches(to: clipboard, forCut: true)
        target.rejectEdit = { _, _ in "Busy" }
        other.view.pasteBranches(from: clipboard)
        #expect(workspace.branchCut != nil && source.board == sample.board && target.board == originalTarget)
        target.rejectEdit = nil
        other.view.pasteBranches(from: clipboard)
        #expect(source.board.nodes[sample.branch.id] == nil && source.board.relationships.isEmpty)
        #expect(
            target.board.parents[sample.branch.id] == target.board.roots[0].id
                && target.board.nodes[sample.leaf.id] == sample.leaf)
        let moved = target.board
        target.apply(target.board.replacingText(sample.leaf.id, with: "Newer"), named: "Typing")
        source.undo()
        #expect(source.board.nodes[sample.branch.id] == nil && target.board.nodes[sample.leaf.id]?.text == "Newer")
        target.undo()
        source.undo()
        #expect(source.board == sample.board && target.board == originalTarget)
        target.redo()
        #expect(target.board == moved && source.board.nodes[sample.leaf.id] == nil)
        target.undo()
        source.apply(source.board.replacingText(sample.leaf.id, with: "After undo"), named: "Typing")
        #expect(!target.canRedo)
        target.redo()
        #expect(target.board == originalTarget && source.board.nodes[sample.leaf.id]?.text == "After undo")
    }

    @Test func transferUndoAndRedoCarryEditedDraftsAndRestorePromptReferences() async throws {
        let prompt = MapNode(text: "Original prompt")
        let agent = MapNode(content: .agent(AgentTopic(task: "Initial task", sourceTextID: prompt.id)))
        let project = MapNode(children: [agent.id], content: .project(ProjectTopic()))
        let root = MapNode(children: [prompt.id, project.id])
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [project, agent, prompt].map { .init(id: $0.id, node: $0) }))
        let disk = MemoryWorkspaceDisk(board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let source = try #require(workspace.boards.first)
        let target = try #require(workspace.board(workspace.createBoard()))
        try workspace.transferBranches([project.id], from: source, to: target, under: nil, positions: [:])
        var edited = ProjectTopic()
        edited.name = "Edited after moving"
        workspace.updateDraft(at: .init(boardID: target.id, nodeID: project.id), content: .project(edited))
        let address = NodeAddress(boardID: target.id, nodeID: agent.id)
        workspace.updateDraft(at: address, content: .agent(AgentTopic(task: "Keep my task")))
        workspace.operations.insert(address)
        source.undo()
        #expect(source.board.nodes[project.id] == nil && target.board.nodes[project.id]?.title == edited.name)
        workspace.operations.remove(address)
        target.undo()
        #expect(source.board.nodes[project.id]?.title == edited.name && target.board.nodes[project.id] == nil)
        #expect(
            source.board.nodes[agent.id]?.content == .agent(AgentTopic(task: "Keep my task", sourceTextID: prompt.id)))
        try await workspace.flush()
        let reopened = WorkspaceStore(disk: disk)
        await reopened.loadIfNeeded()
        #expect(reopened.board(source.id)?.board.nodes[project.id]?.title == edited.name)
        edited.name = "Edited again before redo"
        workspace.updateDraft(at: .init(boardID: source.id, nodeID: project.id), content: .project(edited))
        source.redo()
        #expect(target.board.nodes[project.id]?.title == edited.name && source.board.nodes[project.id] == nil)
        #expect(target.board.nodes[agent.id]?.content == .agent(AgentTopic(task: "Keep my task")))
    }

    @Test func crossBoardReplayCarriesNewGitCardsAndLeavesRemovedCardsDeleted() async throws {
        var project = ProjectTopic()
        project.location = ProjectLocation(directory: "/project", gitCommonDirectory: "/project/.git")
        let card = MapNode(content: .gitChanges(GitChangesTopic()))
        let worktree = MapNode(
            children: [card.id],
            content: .worktree(
                WorktreeTopic(
                    location: WorktreeLocation(
                        directory: "/work", gitCommonDirectory: "/project/.git", branch: "work", commit: "abc",
                        isPrimary: false))))
        let root = MapNode(children: [worktree.id], content: .project(project))
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [worktree, card].map { .init(id: $0.id, node: $0) }))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let source = try #require(workspace.boards.first)
        let target = try #require(workspace.board(workspace.createBoard()))
        try workspace.transferBranches([root.id], from: source, to: target, under: nil, positions: [:])
        target.apply(target.board.deleting([card.id]), named: "Sync Git Changes", recordHistory: false)
        let incoming = try #require(
            target.board.inserting(MapNode(content: .gitChanges(GitChangesTopic())), parent: worktree.id))
        target.apply(incoming.edit, named: "Sync Git Changes", recordHistory: false)
        target.undo()
        #expect(try source.board.validated().nodes[worktree.id]?.children == [incoming.id])
        #expect(source.board.nodes[card.id] == nil && target.board.nodes[incoming.id] == nil)
        target.redo()
        #expect(try target.board.validated().nodes[worktree.id]?.children == [incoming.id])
        #expect(target.board.nodes[card.id] == nil && source.board.nodes[incoming.id] == nil)
    }

    @Test func undoBranchEditingKeepsWorktreeChildrenConsistentWithGitSync() throws {
        var project = ProjectTopic()
        project.location = ProjectLocation(directory: "/project", gitCommonDirectory: "/project/.git")
        let topic = MapNode(text: "Review")
        let worktree = MapNode(
            content: .worktree(
                WorktreeTopic(
                    location: WorktreeLocation(
                        directory: "/work", gitCommonDirectory: "/project/.git", branch: "work", commit: "abc",
                        isPrimary: false))))
        let root = MapNode(children: [topic.id, worktree.id], content: .project(project))
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [topic, worktree].map { .init(id: $0.id, node: $0) }))
        let session = BoardSession(board)
        let clone = try #require(try board.duplicatingBranches([worktree.id], rootPositions: [:]))
        let owner = try #require(clone.ids.first)
        session.apply(clone.edit, named: "Duplicate")
        let card = try #require(
            session.board.inserting(MapNode(content: .gitChanges(GitChangesTopic())), parent: owner))
        session.apply(card.edit, named: "Sync Git Changes", recordHistory: false)
        session.undo()
        #expect(try session.board.validated() == board)
        session.redo()
        #expect(try session.board.validated().parents[card.id] == owner)
        session.apply(
            try session.board.pastingMove([topic.id], under: owner, rootPositions: [:]), named: "Move Branches")
        session.apply(session.board.deleting([card.id]), named: "Sync Git Changes", recordHistory: false)
        session.undo()
        #expect(try session.board.validated().nodes[owner]?.children == [])
        let newCard = try #require(
            session.board.inserting(MapNode(content: .gitChanges(GitChangesTopic())), parent: owner))
        session.apply(newCard.edit, named: "Sync Git Changes", recordHistory: false)
        session.redo()
        #expect(try session.board.validated().nodes[owner]?.children == [newCard.id, topic.id])
    }

    @Test func deletingFoldedRootPlacesSurvivorsAroundOtherLooseRoots() async throws {
        let sample = Sample()
        var board = sample.board
        board.apply(try #require(board.togglingCollapse(sample.root.id)))
        let blocker = try #require(board.inserting(text: "Independent", parent: nil, position: CGPoint(x: 0, y: 120)))
        board.apply(blocker.edit)
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.deleteSelection(keepingChildren: true)
        #expect(session.board.roots.map(\.id) == [sample.branch.id, sample.target.id, blocker.id])
        let layout = TreeLayout.make(board: session.board, sizes: [:])
        let blockerFrame = try #require(layout.nodes[blocker.id]?.subtreeBounds)
        for id in [sample.branch.id, sample.target.id] {
            #expect(try #require(layout.nodes[id]).subtreeBounds.intersects(blockerFrame) == false)
        }
        canvas.view.undoCommand()
        #expect(session.board == board)
    }

    @Test func duplicatePositionDeleteShortcutAndFoldedSelectionFollowTheCanvas() async throws {
        let sample = Sample()
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: sample.board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.focusCanvas()
        canvas.view.duplicateSelection()
        #expect(session.board.roots.count == 2 && canvas.view.selected == [session.board.roots[1].id])
        let positions = TreeLayout.make(board: session.board, sizes: [:])
        let first = try #require(positions.nodes[sample.root.id]?.subtreeBounds)
        let copy = try #require(positions.nodes[session.board.roots[1].id]?.subtreeBounds)
        #expect(first.maxY < copy.minY)
        canvas.view.undoCommand()
        canvas.view.jumpToTopic(sample.branch.id)
        let delete = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0,
                windowNumber: canvas.window.windowNumber, context: nil, characters: "\u{7f}",
                charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        canvas.view.keyDown(with: delete)
        #expect(
            session.board.nodes[sample.root.id]?.children == [sample.leaf.id, sample.target.id]
                && canvas.view.selected == [sample.leaf.id])
        canvas.view.undoCommand()
        canvas.view.jumpToTopic(sample.leaf.id)
        canvas.view.showLevels(2)
        try await canvas.waitForSelectedTopic("Sign in")
        #expect(canvas.view.selected == [sample.branch.id])
        let folded = session.board
        canvas.view.jumpToTopic(sample.leaf.id)
        canvas.view.showLevels(2)
        try await canvas.waitForSelectedTopic("Sign in")
        #expect(session.board == folded && canvas.view.selected == [sample.branch.id])
        canvas.view.showLevels(nil, inSelection: true)
        #expect(session.board == sample.board)
        canvas.view.undoCommand()
        #expect(session.board == folded)
    }
}

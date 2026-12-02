import AppKit
import Testing

@testable import MindMapCore
@testable import MindmapADE

@Suite(.serialized)
@MainActor
struct OutlinePasteCanvasTests {
    @Test func canvasPastesMarkdownUnderTheSelectionAndUndoesTheWholeOutline() async throws {
        var board = MindMapBoard(root: MapNode(text: "Plan"))
        let root = board.roots[0].id
        let old = try #require(board.inserting(text: "Existing", parent: root))
        board.apply(old.edit)
        board.apply(try #require(board.togglingCollapse(root)))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("Design\nUI\nShip", forType: .string)
        item.setString("- Design\n  - UI\n- Ship", forType: DocumentTextView.markdownType)
        clipboard.writeObjects([item])
        let revision = session.layoutRevision
        canvas.view.pasteBranches(from: clipboard)
        let pasted = session.board
        let children = try #require(pasted.nodes[root]?.children)
        #expect(children.compactMap { pasted.nodes[$0]?.text } == ["Existing", "Design", "Ship"])
        #expect(pasted.nodes[root]?.isCollapsed == false)
        #expect(pasted.nodes[children[1]]?.children.compactMap { pasted.nodes[$0]?.text } == ["UI"])
        #expect(canvas.view.selected == Set(children.dropFirst()) && session.layoutRevision == revision + 1)
        canvas.view.undoCommand()
        #expect(session.board == board && !session.canUndo)
        canvas.view.redoCommand()
        #expect(session.board == pasted)
    }

    @Test func unselectedCanvasStacksWholeBranchesAndPlainProseStaysOneTopic() async throws {
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk())
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let original = session.board
        workspace.cameras[session.id] = MapCamera(translation: CGPoint(x: 120, y: 160))
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let prose = "First paragraph.\r\n\r\nSecond paragraph."
        clipboard.setString(prose, forType: .string)
        canvas.view.pasteBranches(from: clipboard)
        #expect(session.board.nodes.count == original.nodes.count + 1)
        #expect(canvas.view.selected.first.flatMap { session.board.nodes[$0]?.text } == prose)
        canvas.view.undoCommand()

        try canvas.click(CGPoint(x: 8, y: 8))
        #expect(canvas.view.selected.isEmpty)
        clipboard.clearContents()
        clipboard.setString("设计\n\t桌面端\n\t移动端\n发布\n\t验证", forType: .string)
        canvas.view.pasteBranches(from: clipboard)
        let roots = Array(session.board.roots.dropFirst(original.roots.count))
        #expect(roots.compactMap { session.board.nodes[$0.id]?.text } == ["设计", "发布"])
        #expect(canvas.view.selected == Set(roots.map(\.id)))
        let layout = TreeLayout.make(board: session.board, sizes: [:])
        let first = try #require(roots.first.flatMap { layout.nodes[$0.id] }?.subtreeBounds)
        let last = try #require(roots.last.flatMap { layout.nodes[$0.id] }?.subtreeBounds)
        #expect(first.maxY < last.minY)
        canvas.view.undoCommand()
        #expect(session.board == original)
    }

    @Test func pastingAListBesideAStickyNoteCreatesAnotherNote() async throws {
        let board = MindMapBoard(root: MapNode(content: .note))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.setString("- First\n- Second", forType: .string)
        canvas.view.pasteBranches(from: clipboard)
        let note = try #require(canvas.view.selected.first.flatMap { session.board.nodes[$0] })
        #expect(session.board.nodes.count == 2 && session.board.roots.count == 2)
        #expect(note.content.kind == .note && note.editableDocument.markdown == "- First\n- Second")
    }

    @Test func plainPasteUsesOnlyTheTextFromACopiedBranchAndUndoRestoresTheBoard() async throws {
        var board = MindMapBoard(root: MapNode(text: "# 发布"))
        let root = board.roots[0].id
        let child = try #require(board.inserting(text: "- [ ]  保留\r\n  **原文**\n", parent: root))
        board.apply(child.edit)
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.focusCanvas()
        #expect(canvas.actions.canPastePlainText && canvas.view.plainTextPasteTarget === canvas.view)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        canvas.view.copyBranches(to: clipboard)
        let original = try #require(clipboard.string(forType: .string))
        canvas.view.pasteBranches(from: clipboard, asPlainText: true)
        let added = try #require(canvas.view.selected.first.flatMap { session.board.nodes[$0] })
        #expect(added.text == original && added.children.isEmpty && session.board.parents[added.id] == root)
        #expect(session.board.nodes.count == board.nodes.count + 1)
        canvas.view.undoCommand()
        #expect(session.board == board)
        canvas.view.redoCommand()
        #expect(session.board.nodes[added.id] == added)

        let other = NSTextField()
        canvas.view.addSubview(other)
        canvas.window.makeFirstResponder(other)
        #expect(!canvas.actions.canPastePlainText && canvas.view.plainTextPasteTarget == nil)
    }

    @Test func plainPasteOnASelectedStickyNotePreservesMarkdownSpelling() async throws {
        let board = MindMapBoard(root: MapNode(content: .note))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let canvas = CanvasFixture(workspace: workspace, session: try #require(workspace.boards.first))
        defer { canvas.close() }
        try await canvas.ready()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let raw = "# 原文\r\n\t- [ ] **保留**\r\n"
        clipboard.setString(raw, forType: DocumentTextView.markdownType)
        canvas.view.pasteBranches(from: clipboard, asPlainText: true)
        let note = try #require(canvas.view.selected.first.flatMap { canvas.view.session.board.nodes[$0] })
        #expect(note.content.kind == .note && note.text == raw)
        #expect(note.editableDocument.blocks.allSatisfy { $0.kind == .paragraph })
    }
}

import AppKit
import Testing

@testable import MindMapCore
@testable import MindmapADE

@Suite(.serialized)
@MainActor
struct BoundaryCanvasTests {
    @Test func creatingNamingClearingAndRemovingABoundaryThroughTheCanvas() async throws {
        let root = MapNode(text: "Account")
        var board = MindMapBoard(root: root)
        let a = try #require(board.inserting(text: "Login", parent: root.id))
        board.apply(a.edit)
        let b = try #require(board.inserting(text: "Register", parent: root.id))
        board.apply(b.edit)
        let c = try #require(board.inserting(text: "Recover", parent: root.id))
        board.apply(c.edit)
        let disk = MemoryWorkspaceDisk(board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        workspace.cameras[board.id] = MapCamera(scale: 1.25, translation: CGPoint(x: 120, y: 160))
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        func center(_ element: NSAccessibilityElement) -> CGPoint {
            let r = canvas.view.convert(canvas.window.convertFromScreen(element.accessibilityFrame()), from: nil)
            return CGPoint(x: r.midX, y: r.midY)
        }
        func topic(_ title: String) throws -> CGPoint {
            center(
                try #require(
                    canvas.view.accessibilityChildren()?.compactMap { $0 as? TopicAccessibilityElement }
                        .first(where: { $0.accessibilityLabel() == title })))
        }
        func boundary() throws -> BoundaryAccessibilityElement {
            try #require(canvas.view.accessibilityChildren()?.compactMap { $0 as? BoundaryAccessibilityElement }.first)
        }
        let first = try topic("Login")
        let second = try topic("Register")
        let last = try topic("Recover")
        try canvas.click(first)
        try canvas.click(last, modifiers: .command)
        #expect(!canvas.actions.canAddBoundary)
        let invalid = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: first)))
        #expect(invalid.item(withTitle: "Add Boundary") == nil)
        try canvas.click(last, modifiers: .command)
        try canvas.click(second, modifiers: .command)
        let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: second)))
        let add = try #require(menu.item(withTitle: "Add Boundary"))
        let revision = session.layoutRevision
        menu.performActionForItem(at: menu.index(of: add))
        let id = try #require(canvas.view.selectedBoundaryID)
        #expect(
            session.board.boundaries[id]?.title == "" && canvas.view.selected.isEmpty && !canvas.actions.canEditMarkers)
        #expect(session.layoutRevision == revision && session.board.nodes == board.nodes)
        try canvas.click(first)
        #expect(canvas.view.selected == [a.id] && canvas.view.selectedBoundaryID == nil)
        let middle = first.y + (second.y - first.y) / 2
        try canvas.click(CGPoint(x: first.x, y: middle))
        #expect(canvas.view.selected.isEmpty && canvas.view.selectedBoundaryID == nil)
        func openTitle() throws -> (NSTextField, NSTextView) {
            canvas.view.mouseDown(with: try canvas.event(.leftMouseDown, at: center(boundary()), clickCount: 2))
            let field = try #require(canvas.view.accessibilityChildren()?.compactMap { $0 as? NSTextField }.first)
            return (field, try #require(field.currentEditor() as? NSTextView))
        }
        let (field, editor) = try openTitle()
        editor.insertText("Launch scope", replacementRange: NSRange(location: 0, length: 0))
        canvas.view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await workspace.flush()
        #expect(await disk.snapshot().boards.first?.boundaries[id]?.title == "Launch scope")
        #expect(canvas.view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(session.board.boundaries[id]?.title == "Launch scope")
        let (again, edit) = try openTitle()
        edit.selectAll(nil)
        edit.deleteBackward(nil)
        #expect(canvas.view.control(again, textView: edit, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(session.board.boundaries[id]?.title == "Launch scope")
        let (clear, text) = try openTitle()
        text.selectAll(nil)
        text.deleteBackward(nil)
        #expect(canvas.view.control(clear, textView: text, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(session.board.boundaries[id]?.title == "")
        let popup = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: center(boundary()))))
        let delete = try #require(popup.item(withTitle: "Delete Boundary"))
        popup.performActionForItem(at: popup.index(of: delete))
        #expect(session.board.boundaries.isEmpty && session.board.nodes == board.nodes)
        canvas.view.undoCommand()
        canvas.view.undoCommand()
        #expect(session.board.boundaries[id]?.title == "Launch scope" && session.layoutRevision == revision)
    }

    @Test func frameTracksVisibleSubtreesAndTheirDragWithoutCapturingTheInterior() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        let a = try #require(board.inserting(text: "A", parent: root))
        board.apply(a.edit)
        let b = try #require(board.inserting(text: "B", parent: root))
        board.apply(b.edit)
        let child = try #require(board.inserting(text: "Detail", parent: a.id))
        board.apply(child.edit)
        let add = try #require(board.addingBoundary(around: [a.id, b.id]))
        board.apply(try #require(add.edit))
        let renderer = MapRenderer(layer: CALayer())
        var layout = TreeLayout.make(board: board, sizes: [:])
        func render(_ viewport: CGRect, drag: MapDragPreview? = nil) {
            renderer.render(
                board: board, layout: layout, camera: MapCamera(), viewport: viewport,
                selection: [], backingScale: 2, drag: drag, revision: 1)
        }
        render(layout.bounds)
        let id = add.id
        let expanded = try #require(renderer.boundaries.geometry(for: id))
        let leafFrame = try #require(layout.nodes[child.id]?.frame)
        #expect(expanded.frame.contains(leafFrame))
        let border = CGPoint(x: expanded.frame.maxX, y: expanded.frame.midY)
        #expect(renderer.boundaries.hitTest(border, scale: 1, selected: nil) == id)
        #expect(
            renderer.boundaries.hitTest(CGPoint(x: expanded.frame.midX, y: expanded.frame.midY), scale: 1, selected: id)
                == nil)
        render(layout.bounds.offsetBy(dx: 5000, dy: 0))
        #expect(renderer.boundaries.visibleIDs(in: expanded.frame).isEmpty)
        render(layout.bounds)
        #expect(renderer.boundaries.geometry(for: id)?.path === expanded.path)
        let drag = MapDragPreview(
            topLevelIDs: [child.id], rootIDs: [], movedIDs: [child.id], offset: CGSize(width: 120, height: 0))
        render(layout.bounds, drag: drag)
        #expect(renderer.boundaries.geometry(for: id)?.frame.maxX == expanded.frame.maxX + 120)
        render(layout.bounds)
        #expect(renderer.boundaries.geometry(for: id)?.frame == expanded.frame)
        board.apply(try #require(board.togglingCollapse(a.id)))
        layout = TreeLayout.make(board: board, sizes: [:])
        render(layout.bounds)
        let folded = try #require(renderer.boundaries.geometry(for: id)?.frame)
        #expect(folded.maxX < expanded.frame.maxX)
        let collapsed = try #require(layout.nodes[a.id])
        #expect(
            folded.contains(CanvasStyle.disclosureFrame(for: collapsed.frame, hiddenCount: collapsed.descendantCount)))
        board.apply(try #require(board.togglingCollapse(root)))
        layout = TreeLayout.make(board: board, sizes: [:])
        render(layout.bounds)
        #expect(renderer.boundaries.geometry(for: id) == nil && board.boundaries[id] != nil)
    }

    @Test func nestedBoundariesLeaveSpaceAroundTheInnerOutlineAndItsTitle() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        func add(_ title: String, under parent: UUID) throws -> UUID {
            let topic = try #require(board.inserting(text: title, parent: parent))
            board.apply(topic.edit)
            return topic.id
        }
        let a = try add("A", under: root)
        let b = try add("B", under: root)
        let c = try add("C", under: root)
        let leaf = try add("Detail", under: a)
        func group(_ members: Set<UUID>) throws -> UUID {
            let result = try #require(board.addingBoundary(around: members))
            board.apply(try #require(result.edit))
            return result.id
        }
        let outer = try group([a, b, c])
        let middle = try group([a, b])
        let inner = try group([leaf])
        board.apply(try #require(board.titlingBoundary(inner, with: "Details")))
        let layout = TreeLayout.make(board: board, sizes: [:])
        let renderer = MapRenderer(layer: CALayer())
        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: layout.bounds, selection: [], backingScale: 2)
        let innerBounds = try #require(renderer.boundaries.geometry(for: inner)?.bounds)
        let middleFrame = try #require(renderer.boundaries.geometry(for: middle)?.frame)
        let outerFrame = try #require(renderer.boundaries.geometry(for: outer)?.frame)
        let gap = CanvasStyle.boundaryNestingGap
        #expect(middleFrame.contains(innerBounds.insetBy(dx: -gap, dy: -gap)))
        #expect(outerFrame.contains(middleFrame.insetBy(dx: -gap, dy: -gap)))
    }
}

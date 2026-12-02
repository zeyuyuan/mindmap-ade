import AppKit
import Testing

@testable import MindMapCore
@testable import MindmapADE

@MainActor
struct BranchLayoutCanvasTests {
    @Test func insertingImmediatelyAfterFoldingUsesTheNewColumnHeight() throws {
        let leaves = (0..<7).map { MapNode(text: String($0)) }
        let large = MapNode(text: "Large", children: leaves.prefix(5).map(\.id))
        let small = MapNode(text: "Small", children: leaves.suffix(2).map(\.id))
        let root = MapNode(text: "Plan", children: [large.id, small.id])
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: (leaves + [large, small]).map { .init(id: $0.id, node: $0) }))
        board.apply(try #require(board.settingLayout(.bothSides, forRoot: root.id)))
        let session = BoardSession(board)
        session.rememberBranchHeights(in: TreeLayout.make(board: board, sizes: [:]))
        session.apply(board.togglingCollapse(large.id), named: "Fold")
        let inserted = try #require(session.board.inserting(text: "New topic", parent: root.id))
        session.apply(inserted.edit, named: "Add Child")
        #expect(session.board.mainBranchSide(inserted.id, under: root.id) == .right)
        #expect(session.board.mainBranchSide(small.id, under: root.id) == .left)
    }

    @Test func foldedRootUsesMeasuredMultilineHeightsAndPreservesItsFold() async throws {
        let short = MapNode(text: "One line")
        let tall = MapNode(text: "One\nTwo\nThree\nFour\nFive")
        let other = MapNode(text: "Another line")
        let root = MapNode(text: "Plan", children: [short.id, tall.id, other.id], isCollapsed: true)
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [short, tall, other].map { .init(id: $0.id, node: $0) }))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.setTreeLayout(.bothSides)
        for _ in 0..<150 where session.board.layoutStyle(ofRoot: root.id) != .bothSides {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.board.mainBranchSide(tall.id, under: root.id) == .right)
        #expect(session.board.mainBranchSide(short.id, under: root.id) == .left)
        #expect(session.board.nodes[root.id]?.isCollapsed == true)
        canvas.view.undoCommand()
        #expect(session.board == board)
    }

    @Test func nativeMenuDragAcrossRootNavigationAndDisclosureUseTheVisibleSide() async throws {
        let leaf = MapNode(text: "Checklist")
        let a = MapNode(text: "Design", children: [leaf.id])
        let b = MapNode(text: "Testing")
        let root = MapNode(text: "Plan", children: [a.id, b.id])
        var board = MindMapBoard(root: root)
        board.apply(BoardEdit(nodes: [a, b, leaf].map { .init(id: $0.id, node: $0) }))
        let arrow = TopicRelationship(source: leaf.id, target: b.id)
        board.apply(BoardEdit(relationships: [.put(arrow)]))
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        workspace.cameras[session.id] = MapCamera(translation: CGPoint(x: 420, y: 300))
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        func frame(_ title: String) throws -> CGRect {
            let element = try #require(
                (canvas.view.accessibilityChildren() ?? []).compactMap { $0 as? TopicAccessibilityElement }.first {
                    $0.accessibilityLabel() == title
                })
            return canvas.view.convert(canvas.window.convertFromScreen(element.accessibilityFrame()), from: nil)
        }
        func center(_ title: String) throws -> CGPoint {
            let rect = try frame(title)
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        func key(_ code: UInt16) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: canvas.window.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: code))
            canvas.view.keyDown(with: event)
        }
        func waitForLeft(_ name: String) async throws {
            for _ in 0..<150 {
                if try frame(name).maxX < frame("Plan").minX { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("\(name) did not appear to the left of its root.")
        }
        let menu = try #require(
            canvas.view.menu(for: canvas.event(.rightMouseDown, at: center("Plan")))?.item(withTitle: "Layout")?.submenu
        )
        #expect(menu.item(withTitle: "Right")?.state == .on)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Both Sides"))
        try await waitForLeft("Testing")
        #expect(canvas.actions.selectedRootLayout == .bothSides)
        let split = session.board
        try key(123)
        #expect(canvas.view.selected == [b.id])
        try key(124)
        #expect(canvas.view.selected == [root.id])
        try key(124)
        #expect(canvas.view.selected == [a.id])
        let nonroot = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: center("Design"))))
        #expect(nonroot.item(withTitle: "Layout") == nil)
        let r = try frame("Plan")
        let target = CGPoint(x: r.minX - 24, y: r.midY + 32)
        canvas.view.mouseDown(with: try canvas.event(.leftMouseDown, at: center("Design")))
        canvas.view.mouseDragged(with: try canvas.event(.leftMouseDragged, at: target))
        #expect(canvas.actions.dropHint == "Release to move to the left side")
        canvas.view.mouseUp(with: try canvas.event(.leftMouseUp, at: target))
        try await waitForLeft("Design")
        #expect(session.board.mainBranchSide(a.id, under: root.id) == .left)
        #expect(session.board.relationships[arrow.id] == arrow && session.board.parents[leaf.id] == a.id)
        #expect(try frame("Checklist").maxX < frame("Design").minX)
        try key(123)
        #expect(canvas.view.selected == [leaf.id])
        try key(124)
        #expect(canvas.view.selected == [a.id])
        let disclosure = try #require(
            (canvas.view.accessibilityChildren() ?? []).compactMap { $0 as? TopicDisclosureAccessibilityElement }.first
            { $0.accessibilityLabel()?.contains("Design") == true })
        let badge = canvas.view.convert(canvas.window.convertFromScreen(disclosure.accessibilityFrame()), from: nil)
        #expect(try badge.maxX < frame("Design").minX)
        try canvas.click(CGPoint(x: badge.midX, y: badge.midY))
        #expect(session.board.nodes[a.id]?.isCollapsed == true)
        canvas.view.undoCommand()
        let moved = session.board
        canvas.view.undoCommand()
        #expect(session.board == split)
        canvas.view.redoCommand()
        #expect(session.board == moved)
        canvas.view.undoCommand()
        canvas.view.undoCommand()
        #expect(session.board == board)
        canvas.view.redoCommand()
        #expect(session.board == split)
    }
}

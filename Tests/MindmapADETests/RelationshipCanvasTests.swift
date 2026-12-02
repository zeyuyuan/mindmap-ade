import AppKit
import Testing

@testable import MindMapCore
@testable import MindmapADE

@Suite(.serialized)
@MainActor
struct RelationshipCanvasTests {
    @Test func connectingLabelingReversingAndDeletingThroughTheCanvas() async throws {
        let first = MapNode(text: "Launch")
        var board = MindMapBoard(root: first)
        let second = try #require(board.inserting(text: "API", parent: nil, position: CGPoint(x: 0, y: 180)))
        board.apply(second.edit)
        let disk = MemoryWorkspaceDisk(board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let camera = MapCamera(scale: 1.25, translation: CGPoint(x: 120, y: 80))
        workspace.cameras[board.id] = camera
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let firstPoint = camera.viewPoint(CGPoint(x: 40, y: 16))
        let secondPoint = camera.viewPoint(CGPoint(x: 40, y: 196))
        // Select in the opposite order to the board so the arrow must follow the clicks.
        try canvas.click(secondPoint)
        try canvas.click(firstPoint, modifiers: .command)
        #expect(canvas.actions.canConnectTopics)
        let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: firstPoint)))
        let item = try #require(menu.item(withTitle: "Connect Topics"))
        let layoutBefore = session.layoutRevision
        menu.performActionForItem(at: menu.index(of: item))
        let id = try #require(session.board.relationships.keys.first)
        #expect(canvas.view.selectedRelationshipID == nil && canvas.view.selected == [first.id])
        #expect(session.board.relationships[id]?.label.isEmpty == true)
        #expect(session.board.relationships[id]?.source == second.id)
        #expect(session.board.relationships[id]?.target == first.id)
        #expect(session.layoutRevision == layoutBefore)
        try canvas.click(firstPoint)
        try canvas.click(secondPoint, modifiers: .command)
        canvas.view.connectTopics()
        #expect(canvas.view.selectedRelationshipID == id && session.board.relationships.count == 1)
        #expect(canvas.view.selected.isEmpty && !canvas.actions.canEditMarkers)
        #expect(session.board.relationships[id]?.source == second.id)
        func labelPoint() throws -> CGPoint {
            let element = try #require(
                canvas.view.accessibilityChildren()?.compactMap { $0 as? RelationshipAccessibilityElement }.first)
            let rect = canvas.view.convert(canvas.window.convertFromScreen(element.accessibilityFrame()), from: nil)
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        let unlabelled = try labelPoint()
        canvas.view.mouseDown(with: try canvas.event(.leftMouseDown, at: unlabelled, clickCount: 2))
        let field = try #require(canvas.view.accessibilityChildren()?.compactMap { $0 as? NSTextField }.first)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("See also", replacementRange: NSRange(location: 0, length: 0))
        canvas.view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await workspace.flush()
        #expect(await disk.snapshot().boards.first?.relationships[id]?.label == "See also")
        #expect(canvas.view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(session.board.relationships[id]?.label == "See also")
        #expect(session.undoTitle == "Undo Edit Relationship Label")
        let editPoint = try labelPoint()
        canvas.view.mouseDown(with: try canvas.event(.leftMouseDown, at: editPoint, clickCount: 2))
        let secondField = try #require(canvas.view.accessibilityChildren()?.compactMap { $0 as? NSTextField }.first)
        let secondEditor = try #require(secondField.currentEditor() as? NSTextView)
        secondEditor.insertText(
            "cancel this", replacementRange: NSRange(location: 0, length: secondEditor.string.utf16.count))
        #expect(
            canvas.view.control(
                secondField, textView: secondEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(session.board.relationships[id]?.label == "See also")
        canvas.view.editSelection()
        let clearField = try #require(canvas.view.accessibilityChildren()?.compactMap { $0 as? NSTextField }.first)
        let clearEditor = try #require(clearField.currentEditor() as? NSTextView)
        clearEditor.selectAll(nil)
        clearEditor.deleteBackward(nil)
        #expect(
            canvas.view.control(
                clearField, textView: clearEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(session.board.relationships[id]?.label == "")
        let lineMenu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: labelPoint())))
        let reverse = try #require(lineMenu.item(withTitle: "Reverse Direction"))
        lineMenu.performActionForItem(at: lineMenu.index(of: reverse))
        #expect(session.board.relationships[id]?.source == first.id)
        canvas.view.deleteSelection()
        #expect(session.board.relationships.isEmpty && session.board.nodes.count == 2)
        canvas.view.undoCommand()
        #expect(session.board.relationships[id]?.target == second.id)
        canvas.view.undoCommand()
        #expect(session.board.relationships[id]?.target == first.id)
        canvas.view.redoCommand()
        #expect(session.board.relationships[id]?.source == first.id)
        #expect(session.layoutRevision == layoutBefore)
    }

    @Test func pickATopicThenDragTheHandleWithOneUndoStep() async throws {
        let first = MapNode(text: "Outline")
        var board = MindMapBoard(root: first)
        let second = try #require(board.inserting(text: "Review", parent: nil, position: CGPoint(x: 260, y: 120)))
        board.apply(second.edit)
        let note = try #require(board.inserting(MapNode(content: .note), parent: nil, position: CGPoint(x: 0, y: 220)))
        board.apply(note.edit)
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let camera = MapCamera(scale: 1.5, translation: CGPoint(x: 80, y: 60))
        workspace.cameras[board.id] = camera
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let a = camera.viewPoint(CGPoint(x: 45, y: 18))
        let b = camera.viewPoint(CGPoint(x: 305, y: 138))
        let paper = camera.viewPoint(CGPoint(x: 45, y: 230))
        let blank = camera.viewPoint(CGPoint(x: 160, y: 175))
        func key(_ code: UInt16) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: canvas.window.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            canvas.view.keyDown(with: event)
        }
        func start() throws {
            let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: a)))
            let item = try #require(menu.item(withTitle: "Connect to Topic…"))
            menu.performActionForItem(at: menu.index(of: item))
        }
        func middle() throws -> CGPoint {
            let element = try #require(
                canvas.view.accessibilityChildren()?.compactMap { $0 as? RelationshipAccessibilityElement }.first)
            let frame = canvas.view.convert(canvas.window.convertFromScreen(element.accessibilityFrame()), from: nil)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        try start()
        canvas.view.mouseMoved(with: try canvas.event(.mouseMoved, at: b))
        try key(53)
        try canvas.click(b)
        #expect(session.board.relationships.isEmpty && !session.canUndo)
        try start()
        try canvas.click(blank)
        try canvas.click(b)
        #expect(session.board.relationships.isEmpty)
        try start()
        try canvas.click(a)
        try canvas.click(paper)
        canvas.view.mouseMoved(with: try canvas.event(.mouseMoved, at: blank))
        canvas.view.mouseMoved(with: try canvas.event(.mouseMoved, at: b))
        #expect(session.board.relationships.isEmpty && canvas.editor == nil)
        let revision = session.layoutRevision
        try canvas.click(b)
        let arrow = try #require(session.board.relationships.values.first)
        #expect(arrow.source == first.id && arrow.target == second.id && arrow.label.isEmpty && arrow.bend == nil)
        #expect(canvas.view.selectedRelationshipID == nil && session.layoutRevision == revision)
        let h = try middle()
        try canvas.click(h)
        #expect(canvas.view.selectedRelationshipID == arrow.id)
        let to = CGPoint(x: h.x + 32, y: h.y - 45)
        canvas.view.mouseDown(with: try canvas.event(.leftMouseDown, at: h))
        canvas.view.mouseDragged(with: try canvas.event(.leftMouseDragged, at: to))
        #expect(session.board.relationships[arrow.id]?.bend == nil)
        #expect(try hypot(middle().x - to.x, middle().y - to.y) < 0.001)
        try key(53)
        canvas.view.mouseUp(with: try canvas.event(.leftMouseUp, at: to))
        #expect(try middle() == h && session.board.relationships[arrow.id]?.bend == nil)
        try canvas.drag(from: h, to: to)
        let bend = try #require(session.board.relationships[arrow.id]?.bend)
        #expect(session.undoTitle == "Undo Bend Relationship" && session.layoutRevision == revision)
        #expect(try hypot(middle().x - to.x, middle().y - to.y) < 0.001)
        canvas.view.undoCommand()
        #expect(try middle() == h && session.board.relationships[arrow.id]?.bend == nil)
        canvas.view.redoCommand()
        canvas.view.reverseRelationship()
        #expect(session.board.relationships[arrow.id]?.bend == bend)
        #expect(try hypot(middle().x - to.x, middle().y - to.y) < 0.001)
        let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: paper)))
        #expect(menu.item(withTitle: "Connect to Topic…") == nil)
        try start()
        try key(125)
        try key(36)
        #expect(canvas.view.selectedRelationshipID == arrow.id && session.board.relationships.count == 1)
    }

    @Test func automaticRoutesUseTheGapAndSkirtAnInterveningCard() throws {
        let a = MapNode(text: "Start")
        var board = MindMapBoard(root: a)
        let b = try #require(board.inserting(text: "Finish", parent: nil, position: CGPoint(x: 280, y: 0)))
        board.apply(b.edit)
        let edge = TopicRelationship(source: a.id, target: b.id)
        func make(_ board: MindMapBoard) throws -> RelationshipRoute {
            let map = TreeLayout.make(board: board, sizes: [:])
            return RelationshipRoute.make(
                arrow: edge, from: try #require(map.nodes[a.id]?.frame), to: try #require(map.nodes[b.id]?.frame),
                layout: map)
        }
        let direct = try make(board)
        #expect(direct.path.boundingBoxOfPath.minX >= 96 && direct.path.boundingBoxOfPath.maxX <= 280)
        #expect(abs(direct.handle.y - direct.baseline.y) < 12)
        let obstacle = try #require(board.inserting(text: "Middle", parent: nil, position: CGPoint(x: 140, y: 0)))
        board.apply(obstacle.edit)
        let detour = try make(board)
        #expect(abs(detour.handle.y - direct.baseline.y) > 20)
        let border = CGPath(rect: CGRect(x: 140, y: 0, width: 96, height: 36), transform: nil)
        let stroke = detour.path.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
        #expect(!stroke.intersects(border))

        board.apply(BoardEdit(relationships: [.put(edge)]))
        let layout = TreeLayout.make(board: board, sizes: [:])
        let renderer = MapRenderer(layer: CALayer())
        func handle(drag: MapDragPreview? = nil) throws -> CGPoint {
            renderer.render(
                board: board, layout: layout, camera: MapCamera(), viewport: layout.bounds,
                selection: [], backingScale: 2, drag: drag, revision: 1)
            return try #require(renderer.relationships.route(for: edge.id)?.handle)
        }
        #expect(try handle() == detour.handle)
        let moved = MapDragPreview(
            topLevelIDs: [obstacle.id], rootIDs: [obstacle.id], movedIDs: [obstacle.id],
            offset: CGSize(width: 0, height: 200))
        #expect(try handle(drag: moved) == direct.handle)
        #expect(try handle() == detour.handle)
    }

    @Test(arguments: [true, false])
    func indexedObstacleQueriesMatchTheVisibleCards(vertical: Bool) throws {
        var board = MindMapBoard()
        var sizes: [UUID: CGSize] = [:]
        for offset in 0..<24 {
            let along = CGFloat(offset * 20 - 180)
            let point = vertical ? CGPoint(x: 12, y: along) : CGPoint(x: along, y: 12)
            let topic = try #require(board.inserting(text: "Card", parent: nil, position: point))
            board.apply(topic.edit)
            let length: CGFloat = offset == 2 ? 375 : 18
            sizes[topic.id] = vertical ? CGSize(width: 32, height: length) : CGSize(width: length, height: 32)
        }
        let layout = TreeLayout.make(board: board, sizes: sizes)
        let index = RelationshipObstacleIndex(layout)
        for offset in stride(from: -200, through: 500, by: 9) {
            let point = vertical ? CGPoint(x: 0, y: offset) : CGPoint(x: offset, y: 0)
            let query = CGRect(origin: point, size: CGSize(width: 30, height: 30))
            #expect(Set(index.nodes(in: query)) == Set(layout.visibleNodes(in: query)))
        }
    }

    @Test func offscreenRoutesSurviveUnrelatedLayoutButReconsiderChangedObstacles() throws {
        let source = MapNode(text: "Source")
        var board = MindMapBoard(root: source)
        let target = try #require(board.inserting(text: "Target", parent: nil, position: .init(x: 300, y: 0)))
        board.apply(target.edit)
        let distant = try #require(board.inserting(text: "Other tree", parent: nil, position: .init(x: 1600, y: 0)))
        board.apply(distant.edit)
        let edge = try #require(board.connecting(source.id, to: target.id))
        board.apply(edge.edit)
        let renderer = RelationshipRenderer()
        let viewport = CGRect(x: 1500, y: -100, width: 320, height: 200)
        func draw(width: CGFloat = 96) throws -> RelationshipRoute {
            let layout = TreeLayout.make(board: board, sizes: [distant.id: CGSize(width: width, height: 36)])
            renderer.update(
                board: board, revision: nil, layout: layout, query: viewport, drag: nil,
                selected: nil, focused: nil, scale: 1, backing: 2)
            #expect(renderer.visibleIDs(in: viewport).isEmpty)
            return try #require(renderer.route(for: edge.id))
        }
        let direct = try draw()
        #expect(try draw(width: 192).path === direct.path)
        board.apply(try #require(board.movingRoot(distant.id, to: .init(x: -1600, y: 0))))
        #expect(try draw().path === direct.path)
        let obstacle = try #require(board.inserting(text: "Obstacle", parent: nil, position: .init(x: 145, y: 0)))
        let remove = board.apply(obstacle.edit)
        let detour = try draw()
        #expect(detour.handle != direct.handle)
        #expect(try draw(width: 150).path === detour.path)
        board.apply(remove)
        #expect(try draw().handle == direct.handle)
    }

    @Test func diagonalArrowClearsTheCardJustAboveItsDestination() throws {
        let start = MapNode(text: "Desktop app")
        var board = MindMapBoard(root: start)
        let destination = try #require(
            board.inserting(text: "Authentication API", parent: nil, position: CGPoint(x: 184, y: 104)))
        board.apply(destination.edit)
        let middle = try #require(
            board.inserting(text: "Session restore", parent: nil, position: CGPoint(x: 167, y: 52)))
        board.apply(middle.edit)
        let sizes = [
            start.id: CGSize(width: 102, height: 36), destination.id: CGSize(width: 135, height: 36),
            middle.id: CGSize(width: 117, height: 36),
        ]
        let layout = TreeLayout.make(board: board, sizes: sizes)
        let arrow = TopicRelationship(source: start.id, target: destination.id)
        let route = RelationshipRoute.make(
            arrow: arrow, from: try #require(layout.nodes[start.id]?.frame),
            to: try #require(layout.nodes[destination.id]?.frame), layout: layout)
        let obstacle = try #require(layout.nodes[middle.id]?.frame)
        let stroke = route.path.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
        #expect(!stroke.intersects(CGPath(rect: obstacle, transform: nil)))
    }

    @Test func routesCullTrackDraggingAndFollowFoldedLayout() throws {
        let root = MapNode(text: "Desktop")
        var board = MindMapBoard(root: root)
        let leaf = try #require(board.inserting(text: "Login", parent: root.id))
        board.apply(leaf.edit)
        let api = try #require(board.inserting(text: "API", parent: nil, position: CGPoint(x: 160, y: 1000)))
        board.apply(api.edit)
        let connection = try #require(board.connecting(leaf.id, to: api.id))
        board.apply(connection.edit)
        let id = connection.id
        let renderer = MapRenderer(layer: CALayer())
        var layout = TreeLayout.make(board: board, sizes: [:])
        func render(_ visible: CGRect, drag: MapDragPreview? = nil) {
            renderer.render(
                board: board, layout: layout, camera: MapCamera(), viewport: visible,
                selection: [], backingScale: 2, drag: drag, revision: 1)
        }
        render(layout.bounds)
        let route = try #require(renderer.relationships.route(for: id))
        let middle = CGPoint(x: route.labelFrame.midX, y: route.labelFrame.midY)
        let region = CGRect(x: middle.x - 20, y: middle.y - 20, width: 40, height: 40)
        render(region)
        #expect(renderer.relationships.visibleIDs(in: region) == [id])
        #expect(renderer.relationships.hitTest(middle, scale: 1, selected: nil) == id)
        #expect(renderer.relationships.route(for: id)?.path === route.path)
        render(region.offsetBy(dx: 4000, dy: 0))
        #expect(renderer.relationships.layer.sublayers?.isEmpty != false)
        let drag = MapDragPreview(
            topLevelIDs: [api.id], rootIDs: [api.id], movedIDs: [api.id], offset: CGSize(width: 180, height: 0))
        render(layout.bounds, drag: drag)
        #expect(renderer.relationships.route(for: id)?.head.currentPoint.x != route.head.currentPoint.x)
        board.apply(try #require(board.togglingCollapse(root.id)))
        layout = TreeLayout.make(board: board, sizes: [:])
        render(layout.bounds)
        #expect(renderer.relationships.route(for: id) == nil && board.relationships[id] != nil)
    }
}

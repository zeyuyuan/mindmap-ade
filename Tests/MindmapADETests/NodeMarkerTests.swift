import AppKit
import BlockDocuments
import MindMapCore
import Testing

@testable import MindmapADE

@MainActor
@Suite(.serialized)
struct NodeMarkerTests {
    private func usage() -> MarkerUsage {
        MarkerUsage(defaults: UserDefaults(suiteName: "MarkerTests." + UUID().uuidString)!)
    }

    @Test func builtInLabelsUseEnglishAndChineseAliasesPreserveUserText() async throws {
        var board = MindMapBoard()
        let id = board.roots[0].id
        for preset in StandardTag.allCases {
            let tag = try #require(board.tag(named: preset.names.chinese))
            #expect(tag == .standard(preset))
            #expect(tag.name == preset.names.english)
            #expect(NodeMarker.tag(tag).label == preset.names.english)
        }
        let custom = try #require(board.tag(named: "客户反馈", creating: true))
        board.apply(try #require(board.setting(.tag(custom), enabled: true, on: [id])))
        board.apply(try #require(board.setting(.tag(.standard(.bug)), enabled: true, on: [id])))
        let presetSearch = try await MapSearch.page(for: "tag:缺陷", in: board, from: .init(root: nil))
        #expect(presetSearch.matches.first?.snippet == "Bug")
        let customSearch = try await MapSearch.page(for: "tag:客户反馈", in: board, from: .init(root: nil))
        #expect(customSearch.matches.first?.snippet == "客户反馈")
        #expect(MarkerCategory.allCases.map(\.title) == ["Tags", "Priority", "Icons"])
    }

    @Test func archiveClipboardAndSearchKeepMarkerIdentity() async throws {
        var board = MindMapBoard(root: MapNode(text: "A"))
        let id = board.roots[0].id
        let custom = try #require(board.tag(named: "Build health", creating: true))
        for m: NodeMarker in [.tag(custom), .priority(.p2), .icon(.tools), .icon(.star)] {
            board.apply(try #require(board.setting(m, enabled: true, on: [id])))
        }
        #expect(board.tag(named: "BUILD HEALTH") == custom)
        let archive = WorkspaceArchive(boards: [board])
        #expect(archive.schemaVersion == 14)
        let reopened = try JSONDecoder().decode(WorkspaceArchive.self, from: JSONEncoder().encode(archive)).validated()
            .boards[0]
        #expect(reopened == board)
        var target = MindMapBoard()
        let copied = try target.pastingBranches(#require(board.copiedBranches([id])), under: nil)
        target.apply(copied.edit)
        #expect(target.nodes[copied.ids[0]]?.markers == board.nodes[id]?.markers)
        #expect(target.customTags == [custom])
        for q in ["priority:p2", "tag:Build health", "icon:tools", "icon:star"] {
            let matches = try await MapSearch.page(for: q, in: target, from: .init(root: nil))
            #expect(matches.matches.map(\.id) == copied.ids)
        }
        let unused = WorkspaceArchive(boards: [MindMapBoard()])
        var existingBoard = MindMapBoard()
        let label = try #require(existingBoard.tag(named: "BUILD HEALTH", creating: true))
        existingBoard.apply(
            try #require(existingBoard.setting(.tag(label), enabled: true, on: [existingBoard.roots[0].id])))
        let merge = try existingBoard.pastingBranches(#require(board.copiedBranches([id])), under: nil)
        existingBoard.apply(merge.edit)
        #expect(existingBoard.customTags == [label])
        #expect(existingBoard.nodes[merge.ids[0]]?.markers.tags == [label])
        #expect(unused.schemaVersion < 13)
    }

    @Test func aSecondIconUpgradesTheArchiveAndUndoRestoresTheSingleIconFormat() throws {
        let legacy = Data(#"{"tags":[],"priority":"P1","icon":"pin"}"#.utf8)
        var topic = MapNode(text: "Follow up")
        topic.markers = try JSONDecoder().decode(NodeMarkers.self, from: legacy)
        #expect(topic.markers.icons == [.pin])
        let single = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(topic.markers)) as? [String: Any])
        #expect(single["icon"] as? String == "pin" && single["icons"] == nil)
        var board = MindMapBoard(root: topic)
        #expect(WorkspaceArchive(boards: [board]).schemaVersion == 13)
        let undo = board.apply(try #require(board.setting(.icon(.star), enabled: true, on: [topic.id])))
        #expect(board.nodes[topic.id]?.markers.icons == [.pin, .star])
        #expect(board.setting(.icon(.star), enabled: true, on: [topic.id]) == nil)
        let retired = WorkspaceArchive(boards: [MindMapBoard()], deletedBoards: [.init(board: board, index: 0)])
        #expect(
            try JSONDecoder().decode(WorkspaceArchive.self, from: JSONEncoder().encode(retired)).validated()
                .schemaVersion == 14)
        let redo = board.apply(undo)
        #expect(WorkspaceArchive(boards: [board]).schemaVersion == 13)
        board.apply(redo)
        board.apply(try #require(board.setting(.icon(.pin), enabled: false, on: [topic.id])))
        #expect(board.nodes[topic.id]?.markers.icons == [.star])
        #expect(WorkspaceArchive(boards: [board]).schemaVersion == 13)
    }

    @Test func shortcutsAreIconOnlyAndLearnFromCommittedActions() async throws {
        let disk = MemoryWorkspaceDisk()
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let root = session.board.roots[0].id
        session.markerUsage = usage()
        let cam = MapCamera(scale: 1, translation: CGPoint(x: 200, y: 160))
        workspace.cameras[session.id] = cam
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: CGPoint(x: 215, y: 175))))
        let row = try #require(menu.items.first?.submenu)
        #expect(row.presentationStyle == .palette)
        #expect(row.items.count == 4)
        #expect(row.items.allSatisfy { $0.title.isEmpty && $0.view is MarkerShortcutView })
        #expect(row.items.compactMap(\.toolTip) == ["P1 · High", "Needs verification", "Blocked", "More Markers…"])
        #expect(row.items.compactMap { $0.accessibilityLabel() } == row.items.compactMap(\.toolTip))
        #expect(menu.item(withTitle: "Add Child") != nil)
        row.performActionForItem(at: 0)
        #expect(session.board.nodes[root]?.markers.priority == .p1)
        session.undo()
        #expect(session.board.nodes[root]?.markers.priority == nil)
        session.redo()
        #expect(session.board.nodes[root]?.markers.priority == .p1)
        let item = NodeMarker.tag(.standard(.bug))
        session.apply(session.board.setting(item, enabled: true, on: [root]), named: "Tag", usedMarkers: [item])
        #expect(session.markerUsage.suggestions(board: session.board, icons: true).contains(item))
        session.undo()
        #expect(!session.markerUsage.suggestions(board: session.board, icons: true).contains(item))
        let blank = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: CGPoint(x: 590, y: 440))))
        #expect(!blank.items.contains { $0.submenu?.presentationStyle == .palette })
    }

    @Test(arguments: [1, 2]) func shortcutStatesChangeOnlyTheUnderline(scale: Int) throws {
        let frame = CGRect(x: 0, y: 0, width: 58, height: 32)
        let width = Int(frame.width) * scale
        let height = Int(frame.height) * scale
        func pixels(_ state: NSControl.StateValue, hover: Bool = false, press: Bool = false) throws -> [UInt32] {
            let button = MarkerShortcutView(marker: .icon(.tools), applied: state)
            button.frame = frame
            if hover {
                let event = try #require(
                    NSEvent.enterExitEvent(
                        with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                        context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
                button.mouseEntered(with: event)
            }
            if press { button.highlight(true) }
            let context = try #require(
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.clear(frame)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            button.draw(button.bounds)
            let buffer = try #require(context.data).assumingMemoryBound(to: UInt32.self)
            return Array(UnsafeBufferPointer(start: buffer, count: width * height))
        }
        let idle = try pixels(.off)
        let hover = try pixels(.off, hover: true)
        let applied = try pixels(.on)
        let mixed = try pixels(.mixed)
        let focused = try pixels(.on, hover: true)
        #expect(idle.contains { $0 != 0 })
        #expect(try pixels(.off, press: true) == hover)
        #expect(try pixels(.on, press: true) == focused)
        #expect(focused != applied)
        #expect(applied != mixed)
        let mark = MarkerGeometry.selectionMark
        let gap = MarkerGeometry.gap
        let baseline = height - Int((frame.height - MarkerGeometry.shortcutSize) / 2) * scale
        let rows = (baseline - Int(mark.height) * scale)..<baseline
        for (snapshot, length) in [
            (hover, mark.width - gap), (applied, mark.width), (mixed, mark.width), (focused, mark.width + gap),
        ] {
            let markWidth = Int(length) * scale
            let left = (width - markWidth) / 2
            let columns = left..<(left + markWidth)
            let changes = idle.indices.filter { idle[$0] != snapshot[$0] }
            #expect(!changes.isEmpty)
            #expect(changes.allSatisfy { idle[$0] == 0 && columns.contains($0 % width) && rows.contains($0 / width) })
        }
    }

    @Test(arguments: [NodeMarker.tag(.standard(.bug)), .icon(.star)])
    func quickMarkerReportsPartialSelectionAndMoreOpensADismissibleChildPanel(marker: NodeMarker) async throws {
        var root = MapNode(text: "Investigate")
        root.markers = NodeMarkers(icons: [.pin])
        root.markers.set(marker, enabled: true)
        var board = MindMapBoard(root: root)
        var second = MapNode(text: "Measure")
        second.markers = NodeMarkers(icons: [.tools])
        board.apply(try #require(board.inserting(second, parent: root.id)).edit)
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        session.markerUsage = usage()
        _ = session.markerUsage.record([marker])
        workspace.cameras[session.id] = MapCamera(scale: 1, translation: CGPoint(x: 200, y: 160))
        workspace.rememberSelection([root.id, second.id], for: session.id)
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let event = try canvas.event(.rightMouseDown, at: CGPoint(x: 215, y: 175))
        let menu = try #require(canvas.view.menu(for: event))
        let row = try #require(menu.items.first?.submenu)
        let button = try #require(row.items.first { $0.toolTip == marker.label })
        #expect(button.state == .off)
        #expect(button.accessibilityValue() as? Int == 2)
        row.performActionForItem(at: row.index(of: button))
        #expect(session.board.nodes[second.id]?.markers.contains(marker) == true)
        #expect(session.board.nodes[second.id]?.markers.icons.first == .tools)
        let updatedMenu = try #require(canvas.view.menu(for: event))
        let updated = try #require(updatedMenu.items.first?.submenu)
        #expect(updated.items.first?.accessibilityValue() as? Int == 1)
        #expect(updated.items.first?.state == .off)
        session.undo()
        #expect(session.board.nodes[root.id]?.markers == root.markers)
        #expect(session.board.nodes[second.id]?.markers == second.markers)

        updated.performActionForItem(at: updated.items.count - 1)
        for _ in 0..<100 where canvas.window.childWindows?.isEmpty != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        let panel = try #require(canvas.window.childWindows?.compactMap { $0 as? MarkerPanel }.first)
        #expect(panel.styleMask == .borderless)
        #expect(panel.frame.width == CanvasStyle.commandPickerWidth)
        #expect(panel.frame.height > 0)
        panel.cancelOperation(nil)
        #expect(canvas.window.childWindows?.contains(panel) != true)
    }

    @Test func markerPanelKeepsItsGapAndFitsTheVisibleScreen() {
        let screen = CGRect(x: -1200, y: 80, width: 1200, height: 800)
        let owner = CGRect(x: -1000, y: 180, width: 800, height: 560)
        let size = CGSize(width: 264, height: 96)
        let gap = MarkerGeometry.panelGap
        let first = CGRect(x: -800, y: 420, width: 100, height: 40)
        let right = MarkerPanel.frame(for: size, beside: first, in: screen, owner: owner)
        #expect(right.minX == first.maxX + gap)
        #expect(right.maxY == first.maxY)
        let last = CGRect(x: -330, y: 420, width: 100, height: 40)
        let left = MarkerPanel.frame(for: size, beside: last, in: screen, owner: owner)
        #expect(left.maxX == last.minX - gap)
        let bottom = CGRect(x: -1100, y: 80, width: 1000, height: 40)
        let above = MarkerPanel.frame(for: size, beside: bottom, in: screen, owner: owner)
        #expect(above.minY == bottom.maxY + gap)
        #expect(screen.insetBy(dx: gap, dy: gap).contains(above))
    }

    @Test func leadingMarkersCenterOnTheTitleAndEveryTagWrapsInOrder() throws {
        let base = CGSize(width: 180, height: 80)
        let leading = NodeMarkers(priority: .p1, icon: .star)
        let title = MarkerGeometry.size(base, markers: leading, kind: .text)
        #expect(
            title == CGSize(width: base.width + MarkerGeometry.leadingInset(leading, kind: .text), height: base.height))
        let tags = StandardTag.allCases.map(NodeTag.standard)
        let markers = NodeMarkers(priority: .p1, tags: tags, icon: .star)
        let card = MarkerGeometry.size(base, markers: markers, kind: .text)
        let layout = MarkerGeometry.Layout(markers, size: card, kind: .text)
        #expect(card.width == title.width)
        #expect(layout.contentHeight == base.height)
        #expect(layout.pieces.map(\.marker) == [.priority(.p1), .icon(.star)] + tags.map(NodeMarker.tag))
        let badge = layout.pieces[0].rect
        let icon = layout.pieces[1].rect
        #expect(badge.minX == MapMetrics.horizontalPadding)
        #expect(badge.midY == base.height / 2 && icon.midY == badge.midY)
        #expect(icon.minX == badge.maxX + MarkerGeometry.gap)
        let chips = layout.pieces.dropFirst(2).map(\.rect)
        #expect(chips.first?.minY == base.height)
        #expect(Set(chips.map(\.minY)).count > 1)
        #expect(chips.last?.maxY == card.height - MapMetrics.verticalPadding)
        for (previous, chip) in zip(chips, chips.dropFirst()) {
            #expect(chip.maxX <= card.width - MapMetrics.horizontalPadding)
            if chip.minY == previous.minY {
                #expect(chip.minX == previous.maxX + MarkerGeometry.gap)
            } else {
                #expect(chip.minX == badge.minX && chip.minY == previous.maxY + MarkerGeometry.gap)
            }
        }
        let wide = MarkerGeometry.Layout(markers, size: CGSize(width: 1200, height: card.height), kind: .text)
        #expect(Set(wide.pieces.dropFirst(2).map { $0.rect.minY }).count == 1)

        let noteSize = MarkerGeometry.size(MapMetrics.noteSize, markers: markers, kind: .note)
        let note = MarkerGeometry.Layout(markers, size: noteSize, kind: .note)
        #expect(noteSize == MapMetrics.noteSize)
        #expect(note.pieces.isEmpty && note.contentHeight == noteSize.height)
    }

    @Test func everyIconFitsBesideAnOrdinaryTitle() {
        let markers = NodeMarkers(priority: .p1, icons: MarkerIcon.allCases)
        let order = [NodeMarker.priority(.p1)] + MarkerIcon.allCases.map(NodeMarker.icon)
        let base = CGSize(width: 154, height: 60)
        let titleSize = MarkerGeometry.size(base, markers: markers, kind: .text)
        let title = MarkerGeometry.Layout(markers, size: titleSize, kind: .text)
        #expect(title.pieces.map(\.marker) == order)
        #expect(title.pieces.allSatisfy { $0.rect.midY == base.height / 2 })
        for (a, b) in zip(title.pieces, title.pieces.dropFirst()) {
            #expect(a.rect.maxX + MarkerGeometry.gap == b.rect.minX)
        }

    }

    @Test(arguments: [MarkerGeometry.tagGlyph, MarkerGeometry.disc, MarkerGeometry.pickerGlyph])
    func glyphsShareTheVisibleExtentOfTheirPriorityBadge(side: CGFloat) throws {
        let scale = 4
        let width = Int(side) * scale
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let context = try #require(
            CGContext(
                data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: 4 * width,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let shapes = (UInt8(0)..<6).map { byte in
            NodeTag.custom(id: UUID(uuid: (byte, byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), name: "Design")
        }
        let tags = StandardTag.allCases.map(NodeTag.standard) + shapes
        for marker in [NodeMarker.priority(.p2)] + MarkerIcon.allCases.map(NodeMarker.icon) + tags.map(NodeMarker.tag) {
            context.clear(rect)
            MarkerArtwork.drawShortcut(marker, in: rect)
            var ink = CGRect.null
            for y in 0..<width {
                for x in 0..<width where bytes[4 * (y * width + x) + 3] > 48 {
                    ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            #expect(max(ink.width, ink.height) >= CGFloat(width - scale), "\(marker) at \(side) pt: \(ink)")
            #expect(abs(ink.midX - CGFloat(width) / 2) <= CGFloat(scale) / 2, "\(marker) at \(side) pt: \(ink)")
            #expect(abs(ink.midY - CGFloat(width) / 2) <= CGFloat(scale) / 2, "\(marker) at \(side) pt: \(ink)")
        }
    }

    @Test func tagChipsRetainTheirPickerSymbolAndTint() throws {
        let side = MarkerGeometry.tagGlyph
        let scale = 2
        let width = Int(side) * scale
        let context = try #require(
            CGContext(
                data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        let glyph = CGRect(x: 0, y: 0, width: side, height: side)
        let chip = CGRect(
            x: -MarkerGeometry.gap, y: (side - MarkerGeometry.disc) / 2, width: 100, height: MarkerGeometry.disc)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        func coloredPixels(_ marker: NodeMarker, chipStyle: Bool) -> Set<Int> {
            context.clear(glyph)
            let rect = chipStyle ? chip : glyph
            MarkerArtwork.image(marker, size: rect.size, style: chipStyle ? .chip : .symbol).draw(in: rect)
            return Set(
                (0..<(width * width)).filter { pixel in
                    let offset = pixel * 4
                    let (r, g, b) = (bytes[offset], bytes[offset + 1], bytes[offset + 2])
                    return max(r, g, b) - min(r, g, b) > 24
                })
        }
        let custom = NodeTag.custom(id: UUID(uuidString: "10120000-0000-0000-0000-000000000001")!, name: "Design")
        for tag in StandardTag.allCases.map(NodeTag.standard) + [custom] {
            let symbol = coloredPixels(.tag(tag), chipStyle: false)
            let applied = coloredPixels(.tag(tag), chipStyle: true)
            #expect(!symbol.isEmpty)
            #expect(symbol.symmetricDifference(applied).count <= max(4, symbol.count / 10), "\(tag)")
        }
    }

    @Test func resourcePriorityAndResourceIconShareACenterAboveMultipleTagRows() throws {
        var node = MapNode(content: .draft(.project))
        node.markers = NodeMarkers(priority: .p2, tags: StandardTag.allCases.map(NodeTag.standard))
        let board = MindMapBoard(root: node)
        let base = CGSize(width: MapMetrics.resourceMinimumWidth, height: MapMetrics.resourceHeight)
        let size = MarkerGeometry.size(base, markers: node.markers, kind: .project)
        let layout = TreeLayout.make(board: board, sizes: [node.id: size])
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        for details: [UUID: String] in [[:], [node.id: "main"]] {
            renderer.render(
                board: board, layout: layout, camera: MapCamera(), viewport: CGRect(origin: .zero, size: size),
                selection: [], backingScale: 2, runtimeDetails: details)
            let layers = try #require(host.sublayers?.first?.sublayers?.first?.sublayers?.first?.sublayers)
            let badge = try #require(layers.first { $0.frame.width == MarkerGeometry.disc && $0.contents != nil })
            let icon = try #require(
                layers.first { $0.frame.width == MapMetrics.resourceIconSize && $0.contents != nil })
            #expect(badge.frame.midY == base.height / 2 && icon.frame.midY == badge.frame.midY)
        }
    }

    @Test func finalTagRowOpensThePickerAndStaysOutsideTheEditor() async throws {
        var node = MapNode(text: "First line\nSecond line\nThird line")
        node.markers = NodeMarkers(priority: .p1, tags: StandardTag.allCases.map(NodeTag.standard), icon: .tools)
        let store = WorkspaceStore(disk: MemoryWorkspaceDisk(board: MindMapBoard(root: node)))
        await store.loadIfNeeded()
        let session = try #require(store.boards.first)
        store.cameras[session.id] = MapCamera(scale: 1, translation: CGPoint(x: 140, y: 120))
        let canvas = CanvasFixture(workspace: store, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let topic = try #require(
            canvas.view.accessibilityChildren()?.compactMap { $0 as? TopicAccessibilityElement }.first)
        let frame = canvas.view.convert(canvas.window.convertFromScreen(topic.accessibilityFrame()), from: nil)
        let geometry = MarkerGeometry.Layout(node.markers, size: frame.size, kind: node.content.kind)
        let last = try #require(geometry.pieces.last?.rect)
        #expect(last.minY > geometry.contentHeight)
        try canvas.click(CGPoint(x: frame.minX + last.midX, y: frame.minY + last.midY))
        let panel = try #require(canvas.window.childWindows?.compactMap { $0 as? MarkerPanel }.first)
        panel.cancelOperation(nil)
        canvas.view.editSelection()
        let scroll = try #require(canvas.editor?.enclosingScrollView)
        #expect(scroll.frame.maxY == geometry.contentHeight)
    }

    @Test func longTagLabelsWrapWithinTheTopicWidth() throws {
        let tag = NodeTag.custom(id: UUID(), name: String(repeating: "键盘导航", count: 8))
        let markers = NodeMarkers(tags: [tag])
        let size = MarkerGeometry.size(
            CGSize(width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight), markers: markers,
            kind: .text)
        let chip = try #require(MarkerGeometry.Layout(markers, size: size, kind: .text).pieces.first?.rect)
        #expect(chip.height > MarkerGeometry.disc && chip.width <= size.width - 2 * MapMetrics.horizontalPadding)
        let label = MarkerGeometry.tagLabel(tag.name)
        let textRect = CGRect(
            x: 0, y: 0, width: chip.width - MarkerGeometry.tagGlyph - 3 * MarkerGeometry.gap,
            height: chip.height - MarkerGeometry.gap)
        let frame = CTFramesetterCreateFrame(
            CTFramesetterCreateWithAttributedString(label), CFRange(location: 0, length: 0),
            CGPath(rect: textRect, transform: nil), nil)
        #expect(CTFrameGetVisibleStringRange(frame).length == label.length)

    }

    @Test func stickyNotesKeepLegacyMarkersInTheArchiveAndExposeOnlyBlockCommands() async throws {
        var note = MapNode(text: "Draft", content: .note)
        note.markers = NodeMarkers(
            priority: .p2, tags: StandardTag.allCases.map(NodeTag.standard), icons: MarkerIcon.allCases)
        var original = MindMapBoard(root: note)
        let topic = MapNode(text: "Topic")
        original.apply(try #require(original.inserting(topic, parent: nil, position: CGPoint(x: 290, y: 0))).edit)
        let archive = try JSONDecoder().decode(
            WorkspaceArchive.self, from: JSONEncoder().encode(WorkspaceArchive(boards: [original]))
        ).validated()
        let board = try #require(archive.boards.first)
        #expect(board.nodes[note.id]?.markers == note.markers)
        for marker: NodeMarker in [.tag(.standard(.bug)), .priority(.p0), .icon(.star)] {
            #expect(board.setting(marker, enabled: true, on: [note.id, topic.id]) == nil)
            #expect(board.setting(marker, enabled: false, on: [note.id]) == nil)
        }
        for query in ["priority:p2", "tag:bug", "icon:star", "Needs verification"] {
            let page = try await MapSearch.page(for: query, in: board, from: .init(root: nil))
            #expect(page.matches.isEmpty)
        }
        let textMatches = try await MapSearch.page(for: "Draft", in: board, from: .init(root: nil))
        #expect(textMatches.matches.map(\.id) == [note.id])

        let disk = MemoryWorkspaceDisk(board: board)
        let store = WorkspaceStore(disk: disk)
        await store.loadIfNeeded()
        let session = try #require(store.boards.first)
        store.cameras[session.id] = MapCamera(scale: 1, translation: CGPoint(x: 100, y: 100))
        store.rememberSelection([note.id, topic.id], for: session.id)
        let canvas = CanvasFixture(workspace: store, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let element = try #require(
            canvas.view.accessibilityChildren()?.compactMap { $0 as? TopicAccessibilityElement }.first {
                $0.accessibilityLabel() == "Draft"
            })
        let frame = canvas.view.convert(canvas.window.convertFromScreen(element.accessibilityFrame()), from: nil)
        #expect(frame.size == MapMetrics.noteSize)
        #expect((element.accessibilityValue() as? String)?.contains("Bug") != true)
        let grip = CGPoint(x: frame.midX, y: frame.minY + CanvasStyle.noteHeaderHeight / 2)
        let mixed = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: grip)))
        #expect(canvas.view.selected.count == 2 && !canvas.actions.canEditMarkers)
        #expect(!mixed.items.contains { $0.submenu?.presentationStyle == .palette })
        canvas.view.showMarkers()
        #expect(canvas.window.childWindows?.isEmpty != false)
        try canvas.click(grip)
        let menu = try #require(canvas.view.menu(for: canvas.event(.rightMouseDown, at: grip)))
        #expect(
            menu.items.map(\.title) == [
                "Edit Sticky Note", "Expand Sticky Note", "Cut", "Copy Sticky Note", "Paste", "Duplicate", "Delete",
            ])
        #expect(!canvas.actions.canEditMarkers)
        canvas.view.editSelection()
        let editor = try #require(canvas.editor as? DocumentTextView)
        canvas.view.showMarkers()
        #expect(canvas.editor === editor && canvas.window.childWindows?.isEmpty != false)
        let paper = try #require(editor.enclosingScrollView?.superview as? StickyNoteEditor)
        for _ in 0..<2 {
            paper.layoutSubtreeIfNeeded()
            #expect(paper.scroll.frame.minY == CanvasStyle.noteHeaderHeight)
            #expect(paper.scroll.frame.maxY == paper.bounds.height)
            paper.onToggleSize?()
        }
        func type(_ value: String) {
            for c in value { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        type(" /p1 /bug ")
        editor.insertNewline(nil)
        type("/todo Review")
        #expect(editor.document.blocks.map(\.kind) == [.paragraph, .task])
        #expect(editor.document.blocks.map(\.text) == ["Draft /p1 /bug ", "Review"])
        try await store.flush()
        let saved = await disk.snapshot().boards[0].nodes[note.id]
        #expect(saved?.markers == note.markers && saved?.document == editor.document)
        canvas.view.focusCanvas()
        session.undo()
        #expect(session.board.nodes[note.id] == note)
        session.redo()
        #expect(session.board.nodes[note.id]?.markers == note.markers)
    }

    @Test func leadingPriorityOpensItsPickerAndLeavesTheEditorFullHeight() async throws {
        var node = MapNode(text: "Ship")
        node.markers = NodeMarkers(priority: .p1)
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: MindMapBoard(root: node)))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        workspace.cameras[session.id] = MapCamera(scale: 1, translation: CGPoint(x: 200, y: 160))
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        let topic = try #require(
            canvas.view.accessibilityChildren()?.compactMap { $0 as? TopicAccessibilityElement }.first)
        let frame = canvas.view.convert(canvas.window.convertFromScreen(topic.accessibilityFrame()), from: nil)
        let header = MapMetrics.minimumNodeHeight
        try canvas.click(
            CGPoint(x: frame.minX + MapMetrics.horizontalPadding + MarkerGeometry.disc / 2, y: frame.minY + header / 2))
        let panel = try #require(canvas.window.childWindows?.compactMap { $0 as? MarkerPanel }.first)
        panel.cancelOperation(nil)
        canvas.view.editSelection()
        let scroll = try #require(canvas.editor?.enclosingScrollView)
        #expect(scroll.frame.minX == MarkerGeometry.disc + MarkerGeometry.gap)
        #expect(scroll.frame.height == MapMetrics.minimumNodeHeight)
    }

    @Test func shortcutDraftUndoCommitAndReload() async throws {
        let n = MapNode(text: "Launch")
        let disk = MemoryWorkspaceDisk(board: MindMapBoard(root: n))
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        session.markerUsage = usage()
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.jumpToTopic(n.id)
        canvas.view.editSelection()
        let editor = try #require(canvas.editor as? CommandTextView)
        func type(_ value: String) {
            for c in value { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        type(" /Ｐ１")
        await Task.yield()
        type(" ")
        #expect(editor.string == "Launch ")
        try await workspace.flush()
        var saved = await disk.snapshot().boards[0].nodes[n.id]
        #expect(saved?.markers.priority == .p1)
        #expect(saved?.text == "Launch ")
        #expect(session.board.nodes[n.id]?.markers.priority == nil)
        editor.undoManager?.undo()
        try await workspace.flush()
        saved = await disk.snapshot().boards[0].nodes[n.id]
        #expect(saved?.markers.priority == nil)
        #expect(editor.string.hasSuffix("/Ｐ１"))
        editor.undoManager?.redo()
        #expect(editor.string == "Launch ")
        type("/缺陷 ")
        canvas.view.focusCanvas()
        #expect(session.board.nodes[n.id]?.markers == NodeMarkers(priority: .p1, tags: [.standard(.bug)]))
        session.undo()
        #expect(session.board.nodes[n.id] == n)
        session.redo()
        try await workspace.flush()
        #expect(await disk.snapshot().boards[0].nodes[n.id]?.markers.priority == .p1)
    }

    @Test func returnAppliesPriorityAndSubmitsTheTopicTitle() async throws {
        let node = MapNode(text: "Launch")
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: MindMapBoard(root: node)))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        session.markerUsage = usage()
        let canvas = CanvasFixture(workspace: workspace, session: session)
        defer { canvas.close() }
        try await canvas.ready()
        canvas.view.jumpToTopic(node.id)
        canvas.view.editSelection()
        let editor = try #require(canvas.editor as? CommandTextView)
        for c in " /p3 /P0" { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(session.board.nodes[node.id]?.markers.priority == .p0)
        #expect(session.board.nodes[node.id]?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "Launch")
    }

    @Test func slashLeavesPathsPastedTextIMEAndCodeAlone() throws {
        let text = DocumentTextView(usingTextLayoutManager: true)
        var converted = 0
        text.commandProvider = { [weak text] in
            [
                InlineTextCommand(
                    title: "P1", aliases: ["p1"], image: { nil }, continuesReturn: true,
                    perform: { range in text?.replaceCommand(range) { converted += 1 } })
            ]
        }
        func type(_ s: String) {
            for c in s { text.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        for s in ["src/p1 ", "/p10 ", "/p1/docs ", "https://app/p1 ", "`code /p1 "] {
            text.load(.init(plainText: ""))
            type(s)
            #expect(converted == 0)
            #expect(text.string == s)
        }
        text.load(.init(blocks: [.init(.code)]))
        text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
        type("/P1 ")
        #expect(converted == 0)
        text.load(.init(plainText: ""))
        text.setSelectedRange(NSRange(location: 0, length: 0))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("/p1", forType: .string)
        #expect(text.readSelection(from: pasteboard, type: .string))
        type(" ")
        #expect(converted == 0)
        text.load(.init(plainText: ""))
        text.setSelectedRange(NSRange(location: 0, length: 0))
        type("/p")
        text.setMarkedText(
            "1", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(text.accept(enter: true) == nil)
        #expect(converted == 0)
    }
}

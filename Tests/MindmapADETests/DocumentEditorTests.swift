import AppKit
import BlockDocuments
import MindMapCore
import Testing

@testable import MindmapADE

@Suite(.serialized)
@MainActor
struct DocumentEditorTests {
    private func editor(_ markdown: String = "") -> DocumentTextView {
        _ = NSApplication.shared
        let view = DocumentTextView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        view.load(BlockDocument(markdown: markdown))
        return view
    }

    private func type(_ text: String, in view: DocumentTextView) {
        for character in text {
            view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    @Test func nativeShortcutsContinueTasksAndUndoReordering() throws {
        let view = editor()
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeFirstResponder(view)
        defer { window.close() }
        type("# 发布", in: view)
        #expect(view.document.blocks.first == .init(.heading1, runs: [.init("发布")]))
        view.insertNewline(nil)
        type("[] 复查", in: view)
        view.insertNewline(nil)
        type("提交", in: view)
        let tasks = view.document
        #expect(tasks.markdown == "# 发布\n- [ ] 复查\n- [ ] 提交")
        view.undoManager?.removeAllActions()
        view.moveCurrentBlock(down: false)
        #expect(view.document.blocks.map(\.text) == ["发布", "提交", "复查"])
        #expect(view.undoManager?.canUndo == true)
        view.undoManager?.undo()
        #expect(view.string.hasSuffix("提交"))
        #expect(DocumentPresentation.document(in: try #require(view.textStorage)) == tasks)
        #expect(view.document == tasks)
    }

    @Test func inlineShorthandAndCrossBlockSelectionUseNativeRichText() throws {
        let view = editor()
        type("**先写**再写", in: view)
        #expect(view.document.blocks.first?.runs == [.init("先写", marks: .bold), .init("再写")])
        view.insertNewline(nil)
        type("next", in: view)
        view.selectAll(nil)
        view.toggleMark(.italic)
        #expect(view.document.blocks.flatMap(\.runs).allSatisfy { $0.marks.contains(.italic) })
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        #expect(view.writeSelection(to: pb, type: .string))
        let copy = editor()
        #expect(copy.readSelection(from: pb, type: .string))
        #expect(copy.document == view.document)
    }

    @Test func selectionReplacementAndInputMethodCompositionPreserveNeighboringBlocks() {
        let view = editor("# Title\n- [ ] a\n- [x] b")
        let end = view.string.utf16.count
        view.setSelectedRange(NSRange(location: end - 1, length: 1))
        view.insertDocument(BlockDocument(markdown: "**替换**  \n续行"))
        #expect(view.document.blocks.last?.kind == .completedTask)
        #expect(view.document.blocks.last?.text == "替换\n续行")
        let before = view.document
        view.setMarkedText(
            "pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: view.selectedRange())
        #expect(view.hasMarkedText() && view.document == before)
        view.insertText("拼", replacementRange: view.markedRange())
        #expect(view.document.blocks.last?.text == "替换\n续行拼")
        #expect(view.document.blocks.first == before.blocks.first)
    }

    @Test func pastingInAHeadingRetainsExactTypographyAcrossBlocks() throws {
        let view = editor("# Existing")
        view.selectAll(nil)
        view.insertDocument(BlockDocument(markdown: "# Title\n- [ ] Body\n`code`"))
        let storage = try #require(view.textStorage)
        func size(_ text: String) -> CGFloat? {
            let range = storage.mutableString.range(of: text)
            guard range.location != NSNotFound else { return nil }
            return (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)?.pointSize
        }
        #expect(size("Title") == DocumentPresentation.headingSizes[0])
        #expect(size("Body") == DocumentPresentation.bodySize)
        #expect(size("code") == DocumentPresentation.bodySize)
    }

    @Test func slashMenuConvertsItsTriggerAndCodePasteKeepsLiteralMarkdown() throws {
        let view = editor()
        type("/code ", in: view)
        #expect(view.document.blocks == [.init(.code)])
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let literal = "# comment\n- [ ] **raw**"
        clipboard.setString(literal, forType: .string)
        #expect(view.readSelection(from: clipboard, type: .string))
        #expect(view.document.blocks == [.init(.code, runs: [.init(literal)])])
        view.insertNewline(nil)
        type("next", in: view)
        #expect(view.document.blocks.last == .init(.paragraph, runs: [.init("next")]))
    }

    @Test func plainPasteReplacesTheSelectionLiterallyAndUndoesInOneStep() throws {
        let view = editor("# Heading\nOriginal")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let item = NSPasteboardItem()
        let raw = "# 标题\n\t- [ ] **literal**\n"
        item.setString(raw, forType: .string)
        item.setString("- alternate", forType: DocumentTextView.markdownType)
        clipboard.writeObjects([item])
        let before = view.document
        let storage = try #require(view.textStorage)
        view.setSelectedRange(storage.mutableString.range(of: "Original"))
        view.pastePlainText(from: clipboard)
        #expect(view.document.blocks.first == before.blocks.first)
        #expect(Array(view.document.blocks.dropFirst()) == BlockDocument(plainText: raw).blocks)
        view.undoManager?.undo()
        #expect(view.document == before)
    }

    @Test func deletingBetweenBlocksIgnoresTheirPresentationMarkers() throws {
        let view = editor("- [ ] a\n- [x] b")
        let storage = try #require(view.textStorage)
        let boundary = storage.mutableString.range(of: "\n")
        view.setSelectedRange(NSRange(location: boundary.location, length: 0))
        view.deleteForward(nil)
        #expect(view.document == BlockDocument(markdown: "- [ ] ab"))
    }

    @Test func draggingTheGutterMovesAWholeBlockWithItsInlineMarks() throws {
        let doc = BlockDocument(markdown: "# Plan\n- [ ] **Review**\n- [x] Ship")
        let host = StickyNoteEditor(document: doc, frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let view = host.textView
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(view)
        defer { window.close() }
        func point(in word: String, gutter: Bool) -> CGPoint {
            let range = (view.string as NSString).range(of: word)
            let screen = view.firstRect(forCharacterRange: range, actualRange: nil)
            var pt = view.convert(window.convertPoint(fromScreen: CGPoint(x: screen.midX, y: screen.midY)), from: nil)
            if gutter { pt.x = DocumentPresentation.gutter / 2 }
            return view.convert(pt, to: nil)
        }
        func mouse(_ kind: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: kind, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let start = point(in: "Review", gutter: true)
        let end = point(in: "Ship", gutter: false)
        view.mouseDown(with: try mouse(.leftMouseDown, at: start))
        #expect(view.isDraggingHandle)
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        view.mouseUp(with: try mouse(.leftMouseUp, at: end))
        #expect(view.document.markdown == "# Plan\n- [x] Ship\n- [ ] **Review**")
    }

    @Test func aLongDocumentHasABoundedPreviewAndScrollsInOneNativeEditor() throws {
        let blocks = (0..<2000).map { BlockDocument.Block(.task, runs: [.init("Verify item " + String($0))]) }
        let doc = BlockDocument(blocks: blocks)
        let limit = DocumentPresentation.previewCharacterLimit
        let preview = DocumentPresentation.attributed(doc, previewLimit: limit)
        #expect(preview.length <= limit)
        #expect(!preview.string.contains("Verify item 1999"))

        let host = StickyNoteEditor(document: doc, frame: CGRect(origin: .zero, size: MapMetrics.noteSize))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let view = host.textView
        let last = NSRange(location: (view.textStorage?.length ?? 0) - 1, length: 1)
        view.scrollRangeToVisible(last)
        #expect(view.visibleRect.minY > 0)
        #expect(view.textLayoutManager != nil)
        #expect(view.document.blocks.last == blocks.last)
    }

    @Test func archiveClipboardAndBoardUndoRetainFormattingOnlyEdits() throws {
        let old = MapNode(text: "# literal", content: .note)
        let session = BoardSession(MindMapBoard(root: old))
        let doc = BlockDocument(blocks: [.init(.heading1, runs: [.init("# literal", marks: .italic)])])
        let updated = old.withDocument(doc)
        #expect(session.apply(BoardEdit(nodes: [.init(id: old.id, node: updated)]), named: "Edit Sticky Note"))
        #expect(session.layoutRevision == 0)
        session.undo()
        #expect(session.board.nodes[old.id] == old)
        session.redo()
        #expect(session.board.nodes[old.id] == updated)
        let archive = WorkspaceArchive(boards: [], deletedBoards: [.init(board: session.board, index: 0)])
        let restored = try JSONDecoder().decode(WorkspaceArchive.self, from: JSONEncoder().encode(archive)).validated()
        #expect(restored.schemaVersion == 12)
        #expect(restored.deletedBoards?.first?.board.nodes[old.id] == updated)
        let copied = try #require(session.board.copiedBranches([old.id]))
        let pasted = try session.board.pastingBranches(copied, under: nil, rootPositions: [old.id: .zero])
        #expect(pasted.edit.nodes.first?.node?.document == doc)
        #expect(updated.mapToolText == doc.markdown)
        let field = try #require(updated.mapFields(isOrigin: false, hasRun: false).first)
        #expect((field.replace?("- [x] shipped"))?.document?.blocks.first?.kind == .completedTask)
    }
}

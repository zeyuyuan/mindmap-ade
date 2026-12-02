import AppKit
import BlockDocuments

extension NSPasteboard {
    var plainTextForPasting: String? { string(forType: .string) ?? string(forType: DocumentTextView.markdownType) }
}

/// One TextKit 2 document view supports native cross-block selection, undo and input methods.
/// Structural commands replace only the affected paragraphs in the text storage.
final class DocumentTextView: CommandTextView {
    typealias Block = BlockDocument.Block
    typealias Presentation = DocumentPresentation

    private let history = UndoManager()
    private var cachedDocument: BlockDocument?
    private var originalSelection: NSAttributedString?
    private var compositionSnapshot: BlockDocument?
    private var trackingArea: NSTrackingArea?
    private var handleParagraph: Int?
    private var handleRect = CGRect.zero
    private var handlePress: (source: Int, start: CGPoint)?
    private var dropTarget: Int?
    private var dropIndicator: NSView?
    var isDraggingHandle: Bool { handlePress != nil }
    static let markdownType = NSPasteboard.PasteboardType("net.daringfireball.markdown")
    private static let blockType = NSPasteboard.PasteboardType("com.zeyuyuan.block-document.v1")
    private static let inlineSuffix = try! NSRegularExpression(
        pattern:
            #"(?<![\\*])\*\*[^*\n]+\*\*$|(?<![\\*])\*[^*\n]+\*$|(?<![\\`])`[^`\n]+`$|(?<!\\)\[[^\]\n]+\]\([^\s)]+\)$"#)

    override var undoManager: UndoManager? { history }

    func load(_ document: BlockDocument) {
        closeCommands()
        isRichText = true
        importsGraphics = false
        allowsUndo = true
        usesFontPanel = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        drawsBackground = false
        insertionPointColor = .controlAccentColor
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = true
        textContainer?.lineFragmentPadding = 0
        textContainerInset = CGSize(width: Presentation.gutter, height: Presentation.verticalInset)
        textStorage?.setAttributedString(Presentation.attributed(document))
        typingAttributes = Presentation.attributes(document.blocks.last?.kind ?? .paragraph)
        NotificationCenter.default.removeObserver(
            self, name: NSTextStorage.didProcessEditingNotification, object: textStorage)
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidChange), name: NSTextStorage.didProcessEditingNotification,
            object: textStorage)
        cachedDocument = document
        history.removeAllActions()
    }

    var document: BlockDocument {
        if hasMarkedText(), let storage = textStorage, let originalSelection {
            if let compositionSnapshot { return compositionSnapshot }
            let stable = NSMutableAttributedString(attributedString: storage)
            stable.replaceCharacters(in: markedRange(), with: originalSelection)
            let value = Presentation.document(in: stable)
            compositionSnapshot = value
            return value
        }
        if let cachedDocument { return cachedDocument }
        let value = textStorage.map { Presentation.document(in: $0) } ?? BlockDocument(blocks: [])
        cachedDocument = value
        return value
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText(), let storage = textStorage {
            let range = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
            originalSelection = storage.attributedSubstring(from: range)
            compositionSnapshot = cachedDocument
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    @objc private func storageDidChange() {
        if isDraggingHandle && textStorage?.editedMask.contains(.editedCharacters) == true { clearHandlePress() }
        cachedDocument = nil
        if handleParagraph != nil { showHandle(at: nil) }
    }

    private func replace(_ range: NSRange, with value: NSAttributedString, caret: Int? = nil) {
        breakUndoCoalescing()
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: value.string) else { return }
        // The text input client matches the insertion font. Direct validated storage edits retain each run's font.
        storage.replaceCharacters(in: range, with: value)
        setSelectedRange(NSRange(location: caret ?? range.location + value.length, length: 0))
        didChangeText()
        breakUndoCoalescing()
    }

    private func setKind(_ kind: Block.Kind, at p: Presentation.Paragraph, removingShortcut: Bool = false) {
        guard let storage = textStorage else { return }
        var block = removingShortcut ? Block() : Presentation.block(p, in: storage)
        if kind == .code {
            block = Block(.code, runs: [.init(block.text)], language: block.language)
        } else {
            block.kind = kind
        }
        if kind != .code { block.language = nil }
        let offset = removingShortcut ? 0 : max(0, selectedRange().location - p.body.location)
        let value = Presentation.attributed(block)
        let caret = p.range.location + min(value.length, Presentation.marker(kind).utf16.count + offset)
        replace(p.range, with: value, caret: caret)
        typingAttributes = Presentation.attributes(kind, language: block.language)
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        guard let input = insertString as? String, !hasMarkedText(), let storage = textStorage else {
            super.insertText(insertString, replacementRange: replacementRange)
            return
        }
        var selection = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        let p = Presentation.paragraph(at: selection.location, in: storage)
        if selection.length == 0 {
            selection.location = max(selection.location, p.body.location)
        }
        if input.contains("\n") || input.contains("\r") {
            if selection != selectedRange() { setSelectedRange(selection) }
            if p.kind == .code {
                let literal = input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
                    of: "\r", with: "\n"
                ).replacingOccurrences(of: "\n", with: "\u{2028}")
                super.insertText(literal, replacementRange: selection)
            } else {
                insertDocument(BlockDocument(markdown: input))
            }
            return
        }
        if input == " ", selection.length == 0, selection.location == NSMaxRange(p.range), p.range.length <= 6 {
            let source = storage.mutableString.substring(with: p.body)
            if p.kind == .paragraph, let kind = Block.Kind(shortcut: source) {
                setKind(kind, at: p, removingShortcut: true)
                return
            }
            if p.kind == .bullet, let kind = Block.Kind(shortcut: source), [.task, .completedTask].contains(kind) {
                setKind(kind, at: p, removingShortcut: true)
                return
            }
        }
        if p.kind != .code, selection.length == 0, ["*", "`", ")"].contains(input),
            applyInlineSuffix(input, before: selection.location, in: p, storage: storage)
        {
            return
        }
        let marks = BlockDocument.Marks(rawValue: typingAttributes[Presentation.marksKey] as? Int ?? 0)
        let link = typingAttributes[.link] as? String
        if selection.length > 0 && (selection.location < p.body.location || NSMaxRange(selection) > NSMaxRange(p.range))
        {
            if selection != selectedRange() { setSelectedRange(selection) }
            insertDocument(BlockDocument(blocks: [Block(runs: [.init(input, marks: marks, link: link)])]))
            return
        }
        typingAttributes = Presentation.attributes(p.kind, marks: marks, link: link, language: p.language)
        super.insertText(input, replacementRange: selection == selectedRange() ? replacementRange : selection)
    }

    private func applyInlineSuffix(
        _ input: String, before end: Int, in p: Presentation.Paragraph, storage: NSTextStorage
    ) -> Bool {
        // Keep synchronous shortcut recognition local even in a very long, unbroken paragraph.
        let start = max(p.body.location, end - 4096)
        guard end > start else { return false }
        let range = NSRange(location: start, length: end - start)
        let candidate = storage.mutableString.substring(with: range) + input
        let ns = candidate as NSString
        guard let match = Self.inlineSuffix.firstMatch(in: candidate, range: NSRange(location: 0, length: ns.length))
        else { return false }
        let source = ns.substring(with: match.range)
        let runs = BlockDocument.inlineRuns(source)
        guard runs.contains(where: { !$0.marks.isEmpty || $0.link != nil }) else { return false }
        let formatted = NSMutableAttributedString()
        for run in runs {
            formatted.append(
                NSAttributedString(
                    string: run.text, attributes: Presentation.attributes(p.kind, marks: run.marks, link: run.link)))
        }
        replace(
            NSRange(location: start + match.range.location, length: match.range.length - input.utf16.count),
            with: formatted)
        typingAttributes = Presentation.attributes(p.kind)
        return true
    }

    override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText(), let storage = textStorage else {
            super.insertNewline(sender)
            return
        }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            insertLineBreak(sender)
            return
        }
        let selection = selectedRange()
        let p = Presentation.paragraph(at: selection.location, in: storage)
        if p.kind != .paragraph, p.body.length == 0, selection.length == 0 {
            setKind(.paragraph, at: p)
            return
        }
        if p.kind == .paragraph && storage.mutableString.substring(with: p.body) == "```" {
            setKind(.code, at: p, removingShortcut: true)
            return
        }
        let next: Block.Kind
        switch p.kind {
        case .bullet: next = .bullet
        case .task, .completedTask: next = .task
        default: next = .paragraph
        }
        let end = Presentation.paragraph(at: NSMaxRange(selection), in: storage)
        let split = max(p.body.location, selection.location)
        let tail = NSRange(location: NSMaxRange(selection), length: NSMaxRange(end.range) - NSMaxRange(selection))
        var remaining = Presentation.block(end, in: storage, clippedTo: tail)
        remaining.kind = next
        remaining.language = nil
        let value = NSMutableAttributedString(string: "\n", attributes: Presentation.attributes(.paragraph))
        value.append(Presentation.attributed(remaining))
        replace(
            NSRange(location: split, length: NSMaxRange(end.range) - split), with: value,
            caret: split + 1 + Presentation.marker(next).utf16.count)
        typingAttributes = Presentation.attributes(next)
    }

    override func insertLineBreak(_ sender: Any?) {
        super.insertText("\u{2028}", replacementRange: selectedRange())
    }

    override func deleteBackward(_ sender: Any?) {
        let range = selectedRange()
        if !hasMarkedText(), let storage = textStorage {
            let p = Presentation.paragraph(at: range.location, in: storage)
            if range.length == 0 && p.kind != .paragraph && range.location <= p.body.location {
                setKind(.paragraph, at: p)
                return
            }
            if deleteAcrossBlocks(range, forward: false, paragraph: p, in: storage) { return }
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        let selection = selectedRange()
        if !hasMarkedText(), let storage = textStorage,
            deleteAcrossBlocks(
                selection, forward: true, paragraph: Presentation.paragraph(at: selection.location, in: storage),
                in: storage)
        {
            return
        }
        super.deleteForward(sender)
    }

    private func deleteAcrossBlocks(
        _ selection: NSRange, forward: Bool, paragraph: Presentation.Paragraph, in storage: NSTextStorage
    ) -> Bool {
        var range = selection
        if range.length == 0 {
            if forward && range.location == NSMaxRange(paragraph.range) && range.location < storage.length {
                range.length = 1
            } else if !forward && range.location == paragraph.range.location && range.location > 0 {
                range = NSRange(location: range.location - 1, length: 1)
            } else {
                return false
            }
        } else if NSMaxRange(range) <= NSMaxRange(paragraph.range) {
            return false
        }
        insertDocument(BlockDocument(blocks: []), replacing: range)
        return true
    }

    func toggleMark(_ mark: BlockDocument.Marks) {
        guard !hasMarkedText(), let storage = textStorage else { return }
        let range = selectedRange()
        let p = Presentation.paragraph(at: range.location, in: storage)
        if range.length == 0 {
            var marks = BlockDocument.Marks(rawValue: typingAttributes[Presentation.marksKey] as? Int ?? 0)
            marks.formSymmetricDifference(mark)
            typingAttributes = Presentation.attributes(
                p.kind, marks: marks, link: typingAttributes[.link] as? String, language: p.language)
            return
        }
        let value = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        let all = NSRange(location: 0, length: value.length)
        var remove = true
        value.enumerateAttributes(in: all) { attrs, _, stop in
            if attrs[Presentation.markerKey] == nil
                && !BlockDocument.Marks(rawValue: attrs[Presentation.marksKey] as? Int ?? 0).contains(mark)
            {
                remove = false
                stop.pointee = true
            }
        }
        value.enumerateAttributes(in: all) { attrs, span, _ in
            guard attrs[Presentation.markerKey] == nil else { return }
            var marks = BlockDocument.Marks(rawValue: attrs[Presentation.marksKey] as? Int ?? 0)
            if remove { marks.subtract(mark) } else { marks.formUnion(mark) }
            let kind = (attrs[Presentation.kindKey] as? String).flatMap(Block.Kind.init(rawValue:)) ?? .paragraph
            value.setAttributes(
                Presentation.attributes(
                    kind, marks: marks, link: attrs[.link] as? String,
                    language: attrs[Presentation.languageKey] as? String), range: span)
        }
        replace(range, with: value)
        setSelectedRange(range)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([
            .capsLock, .numericPad, .function,
        ]) == .command, !hasMarkedText() {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "b":
                toggleMark(.bold)
                return true
            case "i":
                toggleMark(.italic)
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [Self.blockType, Self.markdownType, .string]
    }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [Self.blockType, Self.markdownType, .string]
    }

    override func paste(_ sender: Any?) {
        closeCommands()
        let pasteboard = NSPasteboard.general
        if let type = pasteboard.availableType(from: readablePasteboardTypes),
            readSelection(from: pasteboard, type: type)
        {
            return
        }
        super.paste(sender)
    }

    override func cut(_ sender: Any?) {
        let selection = selectedRange()
        guard selection.length > 0, isEditable, !hasMarkedText() else { return }
        copy(sender)
        insertDocument(BlockDocument(blocks: []), replacing: selection)
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let storage = textStorage, selectedRange().length > 0 else { return false }
        let selection = Presentation.document(in: storage, range: selectedRange())
        if type == Self.blockType {
            guard let data = try? JSONEncoder().encode(selection) else { return false }
            return pboard.setData(data, forType: type)
        }
        return pboard.setString(selection.markdown, forType: type)
    }

    private func pasteIntoCodeBlock(_ text: String) -> Bool {
        guard let storage = textStorage else { return false }
        let selection = selectedRange()
        let block = Presentation.paragraph(at: selection.location, in: storage)
        guard block.kind == .code, selection.location >= block.body.location,
            NSMaxRange(selection) <= NSMaxRange(block.body)
        else { return false }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        insertDocument(BlockDocument(blocks: [Block(.code, runs: [.init(normalized)], language: block.language)]))
        return true
    }

    override func insertLiteralText(_ text: String) {
        if !pasteIntoCodeBlock(text) { insertDocument(BlockDocument(plainText: text)) }
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if let text = pboard.string(forType: .string), pasteIntoCodeBlock(text) { return true }
        if type == Self.blockType, let data = pboard.data(forType: type),
            let doc = try? JSONDecoder().decode(BlockDocument.self, from: data)
        {
            insertDocument(doc)
        } else if let string = pboard.string(forType: type) {
            insertDocument(BlockDocument(markdown: string))
        } else {
            return false
        }
        return true
    }

    func insertDocument(_ incoming: BlockDocument, replacing range: NSRange? = nil) {
        guard let storage = textStorage, !incoming.blocks.isEmpty else { return }
        let selection = range ?? selectedRange()
        let first = Presentation.paragraph(at: selection.location, in: storage)
        let last = Presentation.paragraph(at: NSMaxRange(selection), in: storage)
        let left = NSRange(location: first.range.location, length: selection.location - first.range.location)
        let right = NSRange(location: NSMaxRange(selection), length: NSMaxRange(last.range) - NSMaxRange(selection))
        var blocks = incoming.blocks
        var head = Presentation.block(first, in: storage, clippedTo: left)
        if selection.length == storage.length || (head.runs.isEmpty && blocks[0].kind != .paragraph) {
            head.kind = blocks[0].kind
            head.language = blocks[0].language
        }
        for run in blocks[0].runs { head.append(run) }
        blocks[0] = head
        let tail = Presentation.block(last, in: storage, clippedTo: right)
        for run in tail.runs { blocks[blocks.count - 1].append(run) }
        let value = Presentation.attributed(BlockDocument(blocks: blocks))
        replace(
            NSUnionRange(first.range, last.range), with: value,
            caret: first.range.location + value.length - tail.text.utf16.count)
    }

    private static let commands: [(Block.Kind, String, String)] = [
        (.paragraph, "Text", "text.alignleft"), (.heading1, "Heading 1", "textformat.size.larger"),
        (.heading2, "Heading 2", "textformat.size"), (.heading3, "Heading 3", "textformat.size.smaller"),
        (.bullet, "Bulleted List", "list.bullet"), (.task, "To-do", "checklist"),
        (.quote, "Quote", "text.quote"), (.code, "Code", "chevron.left.forwardslash.chevron.right"),
    ]

    override func permitsCommand(at start: Int) -> Bool {
        guard let storage = textStorage, start < storage.length else { return false }
        let p = Presentation.paragraph(at: start, in: storage)
        let attrs = storage.attributes(at: start, effectiveRange: nil)
        let marks = BlockDocument.Marks(rawValue: attrs[Presentation.marksKey] as? Int ?? 0)
        return p.kind != .code && !marks.contains(.code) && attrs[.link] == nil && super.permitsCommand(at: start)
    }

    override func commands(at start: Int) -> [InlineTextCommand] {
        let extraCommands = super.commands(at: start)
        guard let storage = textStorage else { return extraCommands }
        let p = Presentation.paragraph(at: start, in: storage)
        guard p.kind == .paragraph, p.body.location == start else { return extraCommands }
        let aliases = ["text", "h1", "h2", "h3", "list", "todo", "quote", "code"]
        let chineseAliases = ["正文", "一级标题", "二级标题", "三级标题", "项目列表", "待办", "引用", "代码块"]
        let blocks = Self.commands.enumerated().map { index, value in
            let (kind, title, symbol) = value
            return InlineTextCommand(
                title: title, aliases: [aliases[index], title, chineseAliases[index]],
                image: { NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }, continuesReturn: false
            ) { [weak self] range in
                guard let self, let storage = self.textStorage else { return }
                let p = Presentation.paragraph(at: range.location, in: storage)
                if p.body == range {
                    self.setKind(kind, at: p, removingShortcut: true)
                } else {
                    self.replace(range, with: NSAttributedString())
                    self.setKind(kind, at: Presentation.paragraph(at: range.location, in: storage))
                }
            }
        }
        return blocks + extraCommands
    }

    private func blockMenu() -> NSMenu {
        let menu = NSMenu(title: "Block Type")
        for (kind, title, icon) in Self.commands {
            let item = menu.addItem(withTitle: title, action: #selector(chooseKind(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            item.target = self
            item.representedObject = kind.rawValue
        }
        return menu
    }

    @objc private func chooseKind(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let kind = Block.Kind(rawValue: raw),
            let storage = textStorage
        else { return }
        let p = Presentation.paragraph(at: selectedRange().location, in: storage)
        setKind(kind, at: p)
    }

    @objc private func toggleTask(_ sender: Any?) {
        guard let storage = textStorage else { return }
        let p = Presentation.paragraph(at: selectedRange().location, in: storage)
        if [.task, .completedTask].contains(p.kind) { setKind(p.kind == .task ? .completedTask : .task, at: p) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let change = NSMenuItem(title: "Turn Into", action: nil, keyEquivalent: "")
        change.submenu = blockMenu()
        menu.insertItem(change, at: 0)
        func add(_ title: String, _ action: Selector, at index: Int) {
            let item = menu.insertItem(withTitle: title, action: action, keyEquivalent: "", at: index)
            item.target = self
        }
        add("Move Block Up", #selector(moveBlockUp(_:)), at: 1)
        add("Move Block Down", #selector(moveBlockDown(_:)), at: 2)
        if let storage = textStorage,
            [.task, .completedTask].contains(Presentation.paragraph(at: selectedRange().location, in: storage).kind)
        {
            add("Toggle To-do", #selector(toggleTask(_:)), at: 0)
        }
        return menu
    }

    private func rectForCharacter(at index: Int) -> CGRect {
        guard let window else { return .zero }
        let screen = firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
        return convert(window.convertFromScreen(screen), from: nil)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = super.accessibilityCustomActions() ?? []
        guard let storage = textStorage else { return actions }
        let block = Presentation.paragraph(at: selectedRange().location, in: storage)
        if [.task, .completedTask].contains(block.kind) {
            let title = block.kind == .task ? "Mark To-do Complete" : "Mark To-do Incomplete"
            actions.append(
                NSAccessibilityCustomAction(name: title) { [weak self] in
                    self?.toggleTask(nil)
                    return self != nil
                })
        }
        if block.range.location > 0 {
            actions.append(
                NSAccessibilityCustomAction(name: "Move Block Up") { [weak self] in
                    self?.moveCurrentBlock(down: false)
                    return self != nil
                })
        }
        if NSMaxRange(block.range) < storage.length {
            actions.append(
                NSAccessibilityCustomAction(name: "Move Block Down") { [weak self] in
                    self?.moveCurrentBlock(down: true)
                    return self != nil
                })
        }
        return actions
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited], owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        showHandle(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        showHandle(at: nil)
    }

    private func paragraph(under point: CGPoint, in storage: NSTextStorage) -> Presentation.Paragraph {
        // Hit the layout fragment by height. The gutter itself contains no insertion positions.
        let origin = textContainerOrigin
        let probe = CGPoint(x: 1, y: max(0, point.y - origin.y))
        if let manager = textLayoutManager, let content = manager.textContentManager,
            let fragment = manager.textLayoutFragment(for: probe)
        {
            let index = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            return Presentation.paragraph(at: index, in: storage)
        }
        return Presentation.paragraph(at: characterIndexForInsertion(at: point), in: storage)
    }

    private func showHandle(at point: CGPoint?) {
        let old = handleRect
        if let point, let storage = textStorage {
            let p = paragraph(under: point, in: storage)
            let line = rectForCharacter(at: p.body.location)
            handleParagraph = p.range.location
            handleRect = CGRect(
                x: 0, y: line.minY, width: Presentation.gutter, height: max(line.height, Presentation.listIndent))
        } else {
            handleParagraph = nil
            handleRect = .zero
        }
        if old != handleRect {
            setNeedsDisplay(old)
            setNeedsDisplay(handleRect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if handleParagraph != nil, handleRect.intersects(dirtyRect) {
            let image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: Presentation.handlePointSize, weight: .medium))
            if let image {
                let rect = NSRect(
                    x: handleRect.midX - image.size.width / 2, y: handleRect.midY - image.size.height / 2,
                    width: image.size.width, height: image.size.height)
                image.draw(
                    in: rect, from: .zero, operation: .sourceOver, fraction: Presentation.handleOpacity,
                    respectFlipped: true, hints: nil)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty, let storage = textStorage
        else {
            super.mouseDown(with: event)
            return
        }
        showHandle(at: point)
        if handleRect.contains(point), let source = handleParagraph {
            handlePress = (source, event.locationInWindow)
            return
        }
        let p = paragraph(under: point, in: storage)
        if [.task, .completedTask].contains(p.kind) {
            let box = rectForCharacter(at: p.range.location)
            let body = rectForCharacter(at: p.body.location)
            if point.y >= box.minY && point.y <= box.maxY && point.x >= box.minX && point.x < body.minX {
                setSelectedRange(NSRange(location: p.body.location, length: 0))
                toggleTask(nil)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press = handlePress, let storage = textStorage else {
            super.mouseDragged(with: event)
            return
        }
        let windowPoint = event.locationInWindow
        if dropTarget == nil
            && hypot(windowPoint.x - press.start.x, windowPoint.y - press.start.y) < Presentation.dragThreshold
        {
            return
        }
        if !visibleRect.contains(convert(windowPoint, from: nil)) { autoscroll(with: event) }
        let block = paragraph(under: convert(windowPoint, from: nil), in: storage)
        let target = block.range.location
        dropTarget = target
        if dropIndicator == nil {
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            addSubview(line)
            dropIndicator = line
        }
        let after = press.source < target
        let edge = rectForCharacter(at: after ? NSMaxRange(block.range) : target)
        dropIndicator?.frame = CGRect(
            x: Presentation.gutter, y: after ? edge.maxY : edge.minY,
            width: max(0, bounds.width - 2 * Presentation.gutter), height: Presentation.dropLineWidth)
    }

    override func mouseUp(with event: NSEvent) {
        guard let press = handlePress, let storage = textStorage else {
            super.mouseUp(with: event)
            return
        }
        let target = dropTarget
        clearHandlePress()
        if let target {
            moveBlock(from: press.source, to: target)
        } else {
            let block = Presentation.paragraph(at: press.source, in: storage)
            setSelectedRange(NSRange(location: block.body.location, length: 0))
            blockMenu().popUp(
                positioning: nil, at: CGPoint(x: handleRect.maxX, y: handleRect.maxY), in: self)
        }
    }

    private func clearHandlePress() {
        handlePress = nil
        dropTarget = nil
        dropIndicator?.removeFromSuperview()
        dropIndicator = nil
    }

    @objc private func moveBlockUp(_ sender: Any?) { moveCurrentBlock(down: false) }
    @objc private func moveBlockDown(_ sender: Any?) { moveCurrentBlock(down: true) }

    func moveCurrentBlock(down: Bool) {
        guard let storage = textStorage else { return }
        let p = Presentation.paragraph(at: selectedRange().location, in: storage)
        let next = down ? NSMaxRange(p.range) + 1 : p.range.location - 1
        guard (0...storage.length).contains(next) else { return }
        moveBlock(from: p.range.location, to: Presentation.paragraph(at: next, in: storage).range.location)
    }

    private func moveBlock(from source: Int, to destination: Int) {
        guard source != destination, let storage = textStorage else { return }
        let a = Presentation.paragraph(at: source, in: storage)
        let b = Presentation.paragraph(at: destination, in: storage)
        let range = NSUnionRange(a.range, b.range)
        let result = NSMutableAttributedString()
        let moving = storage.attributedSubstring(from: a.range)
        let newline = NSAttributedString(string: "\n", attributes: Presentation.attributes(.paragraph))
        let newStart: Int
        if source < destination {
            let rest = NSRange(location: NSMaxRange(a.range) + 1, length: NSMaxRange(b.range) - NSMaxRange(a.range) - 1)
            result.append(storage.attributedSubstring(from: rest))
            result.append(newline)
            newStart = range.location + result.length
            result.append(moving)
        } else {
            newStart = destination
            result.append(moving)
            result.append(newline)
            result.append(
                storage.attributedSubstring(from: NSRange(location: destination, length: source - destination - 1)))
        }
        replace(range, with: result, caret: newStart + a.body.location - a.range.location)
        scrollRangeToVisible(selectedRange())
    }
}

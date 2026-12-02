import AppKit

/// The host supplies actions. This text view knows nothing about boards or node metadata.
struct InlineTextCommand {
    let title: String
    let aliases: [String]
    let image: () -> NSImage?
    let continuesReturn: Bool
    let perform: (NSRange) -> Void
}

class CommandTextView: NSTextView {
    var commandProvider: (() -> [InlineTextCommand])?
    private var start: Int?
    private var source: [InlineTextCommand] = []
    private var suggestions: [InlineTextCommand] = []
    private var choice: Int?
    private var isPasting = false
    private let list = CommandSuggestionsView()
    private static let boundaries = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。！？；、"))

    func commands(at start: Int) -> [InlineTextCommand] { commandProvider?() ?? [] }
    func permitsCommand(at start: Int) -> Bool {
        guard let value = textStorage?.mutableString else { return false }
        // Guard literal Markdown spans as well as documents with attributed code runs.
        let from = max(0, start - 2048)
        let prefix =
            value.substring(with: NSRange(location: from, length: start - from)).split(
                separator: "\n", omittingEmptySubsequences: false
            ).last ?? ""
        var open = 0
        var run = 0
        var escaped = false
        for ch in prefix {
            if ch == "`" && !escaped {
                run += 1
                continue
            }
            if run > 0 {
                if open == 0 { open = run } else if open == run { open = 0 }
                run = 0
            }
            escaped = ch == "\\" && !escaped
        }
        if run > 0 { if open == 0 { open = run } else if open == run { open = 0 } }
        return open == 0
    }

    private func token() -> (NSRange, String)? {
        guard let start, start >= 0, !hasMarkedText(), let str = textStorage?.mutableString else { return nil }
        let selection = selectedRange()
        let end = selection.location
        guard selection.length == 0, end > start, end - start <= 96, end <= str.length else { return nil }
        if start > 0, !isBoundary(str, at: start - 1) { return nil }
        if end < str.length, !isBoundary(str, at: end) { return nil }
        let range = NSRange(location: start, length: end - start)
        let raw = str.substring(with: range).precomposedStringWithCompatibilityMapping.lowercased()
        guard raw.first == "/", raw.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
            permitsCommand(at: start)
        else { return nil }
        return (range, String(raw.dropFirst()))
    }

    private func isBoundary(_ str: NSString, at i: Int) -> Bool {
        UnicodeScalar(str.character(at: i)).map(Self.boundaries.contains) ?? false
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let input = (insertString as? NSAttributedString)?.string ?? insertString as? String
        let selection = selectedRange()
        let atCaret = replacementRange.location == NSNotFound || replacementRange == selection
        let composing = hasMarkedText()
        if !composing, atCaret, selection.length == 0, input == " ", accept(enter: false) != nil { return }
        super.insertText(insertString, replacementRange: replacementRange)
        guard !isPasting, !hasMarkedText() else {
            closeCommands()
            return
        }
        if !composing, input == "/" || input == "／" {
            start = selectedRange().location - 1
            if let start, token() != nil { source = commands(at: start) }
        }
        refreshCommands()
    }

    override func deleteBackward(_ sender: Any?) {
        super.deleteBackward(sender)
        refreshCommands()
    }

    override func paste(_ sender: Any?) {
        closeCommands()
        isPasting = true
        defer { isPasting = false }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) { pastePlainText(from: .general) }

    func pastePlainText(from pasteboard: NSPasteboard) {
        guard isEditable, !hasMarkedText(), let text = pasteboard.plainTextForPasting, !text.isEmpty else { return }
        closeCommands()
        insertLiteralText(text)
    }

    func insertLiteralText(_ text: String) {
        super.insertText(text, replacementRange: selectedRange())
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        list.removeFromSuperview()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    override func mouseDown(with event: NSEvent) {
        closeCommands()
        super.mouseDown(with: event)
    }
    override func resignFirstResponder() -> Bool {
        let resign = super.resignFirstResponder()
        if resign { closeCommands() }
        return resign
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { closeCommands() }
        super.viewWillMove(toWindow: newWindow)
    }

    func closeCommands() {
        start = nil
        source = []
        suggestions = []
        choice = nil
        list.removeFromSuperview()
    }

    private func matches(_ query: String, _ c: InlineTextCommand, exact: Bool) -> Bool {
        c.aliases.contains { name in
            let name = name.precomposedStringWithCompatibilityMapping.lowercased()
            return exact ? name == query : name.hasPrefix(query)
        }
    }

    private func refreshCommands() {
        guard start != nil else { return }
        guard let (_, q) = token() else {
            closeCommands()
            return
        }
        let exact = source.filter { matches(q, $0, exact: true) }
        suggestions =
            exact + source.filter { !matches(q, $0, exact: true) && (q.isEmpty || matches(q, $0, exact: false)) }
        choice = exact.count == 1 ? 0 : nil
        guard !suggestions.isEmpty else {
            list.removeFromSuperview()
            return
        }
        showCommands()
    }
    private func showCommands() {
        guard let window, let host = window.contentView, window.firstResponder === self else { return }
        list.show(
            suggestions, selected: choice, in: host,
            caret: host.convert(
                window.convertFromScreen(firstRect(forCharacterRange: selectedRange(), actualRange: nil)), from: nil)
        ) { [weak self] i in
            guard let self, let (range, _) = self.token(), self.suggestions.indices.contains(i) else { return }
            let action = self.suggestions[i]
            self.closeCommands()
            action.perform(range)
        }
    }

    /// The result tells the responder whether Return should also submit a title or start a new block.
    func accept(enter: Bool) -> Bool? {
        guard let (range, query) = token(), !suggestions.isEmpty else { return nil }
        let exact = suggestions.filter { matches(query, $0, exact: true) }
        let cmd: InlineTextCommand?
        if enter, let choice { cmd = suggestions[choice] } else { cmd = exact.count == 1 ? exact.first : nil }
        guard let cmd else { return nil }
        closeCommands()
        cmd.perform(range)
        return cmd.continuesReturn
    }

    override func doCommand(by selector: Selector) {
        if !hasMarkedText(), start != nil {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                closeCommands()
                return
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                if !suggestions.isEmpty {
                    let down = selector == #selector(NSResponder.moveDown(_:))
                    choice =
                        choice.map { ($0 + (down ? 1 : -1) + suggestions.count) % suggestions.count }
                        ?? (down ? 0 : suggestions.count - 1)
                    showCommands()
                    return
                }
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty
                    != false, accept(enter: true) == false
                {
                    return
                }
            default: closeCommands()
            }
        }
        super.doCommand(by: selector)
    }

    func replaceCommand(_ range: NSRange, applying change: () -> Void) {
        guard !hasMarkedText(), let storage = textStorage, NSMaxRange(range) <= storage.length else { return }
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: "") else { return }
        let undo = undoManager
        undo?.beginUndoGrouping()
        storage.replaceCharacters(in: range, with: "")
        setSelectedRange(NSRange(location: range.location, length: 0))
        change()
        didChangeText()
        undo?.endUndoGrouping()
        breakUndoCoalescing()
    }
}

private final class CommandSuggestionsView: NSVisualEffectView {
    private var apply: ((Int) -> Void)?
    private let stack = NSStackView()
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        addSubview(stack)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(
        _ commands: [InlineTextCommand], selected: Int?, in host: NSView, caret: NSRect, apply: @escaping (Int) -> Void
    ) {
        self.apply = apply
        let first = max(0, (selected ?? 0) - 5)
        let visible = commands.indices.dropFirst(first).prefix(6)
        for b in stack.arrangedSubviews {
            stack.removeArrangedSubview(b)
            b.removeFromSuperview()
        }
        let width = min(CanvasStyle.commandPickerWidth, max(1, host.bounds.width - 16))
        for i in visible {
            let command = commands[i]
            let b = NSButton(
                title: command.title, image: command.image() ?? NSImage(), target: self, action: #selector(pick(_:)))
            b.tag = i
            b.isBordered = false
            b.imagePosition = .imageLeading
            b.alignment = .left
            b.controlSize = .small
            b.refusesFirstResponder = true
            b.setAccessibilityLabel(command.title)
            b.wantsLayer = true
            b.layer?.cornerRadius = 4
            if selected == i {
                b.layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
                b.contentTintColor = .alternateSelectedControlTextColor
            }
            stack.addArrangedSubview(b)
            b.widthAnchor.constraint(equalToConstant: max(1, width - 8)).isActive = true
            b.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        let height = CGFloat(visible.count) * 24 + 8
        let below = host.isFlipped ? caret.maxY + 4 : caret.minY - 4 - height
        let above = host.isFlipped ? caret.minY - 4 - height : caret.maxY + 4
        let y = (below >= host.bounds.minY && below + height <= host.bounds.maxY) ? below : above
        frame = CGRect(
            x: max(4, min(caret.minX, host.bounds.width - width - 4)),
            y: max(4, min(y, host.bounds.height - height - 4)), width: width, height: height)
        stack.frame = bounds.insetBy(dx: 4, dy: 4)
        if superview !== host { host.addSubview(self, positioned: .above, relativeTo: nil) }
    }
    @objc private func pick(_ b: NSButton) { apply?(b.tag) }
}

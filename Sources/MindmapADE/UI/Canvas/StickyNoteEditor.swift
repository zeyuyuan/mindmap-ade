import AppKit
import BlockDocuments

/// The paper, drag strip and expansion belong to the canvas. The editor only knows about documents.
final class StickyNoteEditor: NSView {
    let scroll: DocumentEditorView
    var textView: DocumentTextView { scroll.textView }
    let provisionalFrame: CGRect
    let original: BlockDocument
    var onToggleSize: (() -> Void)?
    private let sizeButton = NSButton()
    private let grip = CALayer()
    var expanded = false {
        didSet {
            updateButton()
            needsLayout = true
        }
    }

    override var isFlipped: Bool { true }

    init(document: BlockDocument, frame: CGRect) {
        self.scroll = DocumentEditorView(document: document)
        self.original = document
        self.provisionalFrame = frame
        super.init(frame: CGRect(origin: .zero, size: frame.size))
        wantsLayer = true
        layer?.cornerRadius = CanvasStyle.noteRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.addSublayer(grip)
        grip.cornerRadius = CanvasStyle.noteGripSize.height / 2
        textView.setAccessibilityLabel("Sticky note text")
        textView.setAccessibilityHelp("Type slash for block types. Use the contextual menu to change or move a block.")
        addSubview(scroll)
        sizeButton.bezelStyle = .toolbar
        sizeButton.controlSize = .small
        sizeButton.isBordered = false
        sizeButton.imagePosition = .imageOnly
        sizeButton.refusesFirstResponder = true
        sizeButton.target = self
        sizeButton.action = #selector(toggleSize)
        addSubview(sizeButton)
        updateButton()
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let header = CanvasStyle.noteHeaderHeight
        scroll.frame = CGRect(x: 0, y: header, width: bounds.width, height: max(0, bounds.height - header))
        sizeButton.frame = CGRect(
            x: bounds.maxX - header - CanvasStyle.noteRadius, y: 0, width: header, height: header)
        grip.isHidden = expanded
        grip.frame = CanvasStyle.noteGripFrame(width: bounds.width)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        // Pass the drag strip through to the canvas's normal multi-selection and drag handling.
        if hit === self && !expanded { return nil }
        return hit
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = CanvasStyle.notePaperColor.cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
            grip.backgroundColor = NSColor.tertiaryLabelColor.cgColor
        }
    }

    private func updateButton() {
        let name = expanded ? "Collapse Sticky Note" : "Expand Sticky Note"
        let symbol = expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        sizeButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
        sizeButton.toolTip = name
        sizeButton.setAccessibilityLabel(name)
    }

    @objc private func toggleSize() { onToggleSize?() }
}

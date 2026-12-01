import AppKit
import BlockDocuments

/// Embeddable block editor. The host provides a frame, background and editing lifecycle.
final class DocumentEditorView: NSScrollView {
    let textView = DocumentTextView(usingTextLayoutManager: true)

    init(document: BlockDocument) {
        super.init(frame: .zero)
        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        textView.load(document)
        documentView = textView
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let viewport = contentSize
        textView.minSize = CGSize(width: 0, height: viewport.height)
        if textView.frame.width != viewport.width || textView.frame.height < viewport.height {
            textView.setFrameSize(CGSize(width: viewport.width, height: max(viewport.height, textView.frame.height)))
        }
    }
}

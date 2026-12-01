import AppKit
import MindMapCore

nonisolated final class MarkerShortcutPalette: NSMenu, NSMenuDelegate {
    private var handledSelection = false

    override init(title: String) {
        super.init(title: title)
        presentationStyle = .palette
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func menuWillOpen(_ menu: NSMenu) { handledSelection = false }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        // AppKit dismisses a keyboard-chosen custom item without pressing its button.
        guard item == nil, let chosen = highlightedItem, let event = NSApp.currentEvent,
            event.type == .keyDown, [36, 49, 76].contains(event.keyCode),
            event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift])
        else { return }
        performActionForItem(at: index(of: chosen))
    }

    override func performActionForItem(at index: Int) {
        guard !handledSelection else { return }
        handledSelection = true
        super.performActionForItem(at: index)
    }
}

/// Draw the glyph at the window's backing scale while AppKit tracks the menu.
final class MarkerShortcutView: NSButton {
    private let marker: NodeMarker?
    private let applied: NSControl.StateValue
    private var tracking: NSTrackingArea?
    private var hovered = false

    init(marker: NodeMarker?, applied: NSControl.StateValue) {
        self.marker = marker
        self.applied = applied
        let side = MarkerGeometry.shortcutSize + 2 * MarkerGeometry.gap
        super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
        autoresizingMask = [.width]
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        let label = marker?.label ?? "More Markers…"
        toolTip = label
        setAccessibilityLabel(label)
        if marker != nil {
            setAccessibilityRole(.checkBox)
            setAccessibilityValue(NSNumber(value: applied == .mixed ? 2 : applied.rawValue))
        }
        target = self
        action = #selector(choose(_:))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var allowsVibrancy: Bool { false }
    override var isFlipped: Bool { false }

    @objc private func choose(_ sender: NSButton) {
        guard let item = enclosingMenuItem, let menu = item.menu else { return }
        let index = menu.index(of: item)
        (menu.supermenu ?? menu).cancelTracking()
        menu.performActionForItem(at: index)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways, .enabledDuringMouseDrag],
            owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let side = MarkerGeometry.pickerGlyph
        let bottom = bounds.midY - MarkerGeometry.shortcutSize / 2
        let glyph = backingAlignedRect(
            CGRect(
                x: bounds.midX - side / 2, y: bottom + MarkerGeometry.shortcutSize - side, width: side, height: side),
            options: .alignAllEdgesNearest)
        MarkerArtwork.drawShortcut(marker, in: glyph)
        let highlighted = hovered || isHighlighted || enclosingMenuItem?.isHighlighted == true
        guard applied != .off || highlighted else { return }
        var mark = MarkerGeometry.selectionMark
        if applied == .off {
            mark.width -= MarkerGeometry.gap
            mark.height /= 2
        } else if highlighted {
            mark.width += MarkerGeometry.gap
        }
        let rect = backingAlignedRect(
            CGRect(x: bounds.midX - mark.width / 2, y: bottom, width: mark.width, height: mark.height),
            options: .alignAllEdgesNearest)
        if applied == .off {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        } else {
            MarkerArtwork.drawSelection(in: rect, mixed: applied == .mixed)
        }
    }
}

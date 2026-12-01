import SwiftUI

struct CanvasSearchField: NSViewRepresentable {
    @Binding var query: String
    let placeholder: String
    let accessibilityLabel: String
    var focusRequest = 0
    var moveSelection: ((Int) -> Void)?
    let submit: () -> Void
    var close: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(accessibilityLabel)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
        guard coordinator.focusRequest != focusRequest else { return }
        coordinator.focusRequest = focusRequest
        DispatchQueue.main.async { [weak field] in field?.selectText(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: CanvasSearchField
        var focusRequest: Int?

        init(_ parent: CanvasSearchField) { self.parent = parent }

        func controlTextDidBeginEditing(_ notification: Notification) { parent.focusChanged?(true) }
        func controlTextDidEndEditing(_ notification: Notification) { parent.focusChanged?(false) }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.query = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                guard let move = parent.moveSelection else { return false }
                move(-1)
            case #selector(NSResponder.moveDown(_:)):
                guard let move = parent.moveSelection else { return false }
                move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                guard let close = parent.close else { return false }
                close()
            default: return false
            }
            return true
        }
    }
}

import AppKit
import SwiftUI

/// A transient child panel keeps the map visible all the way to the edge of the picker.
final class MarkerPanel: NSPanel {
    private let anchor: () -> CGRect?
    private let didClose: (MarkerPanel) -> Void
    private var measuredSize = CGSize.zero
    private var eventMonitor: Any?
    private var ended = false

    init(anchor: @escaping () -> CGRect?, didClose: @escaping (MarkerPanel) -> Void) {
        self.anchor = anchor
        self.didClose = didClose
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        title = "Node Markers"
        setAccessibilityLabel(title)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func present(_ picker: MarkerPicker, in owner: NSWindow) {
        appearance = owner.appearance
        let host = NSHostingView(
            rootView: picker.fixedSize()
                .background(Color(nsColor: .controlBackgroundColor).opacity(MarkerGeometry.panelSurfaceOpacity))
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { [weak self] size in
                    self?.resize(to: size)
                })
        let material = MarkerPanelSurface()
        material.addSubview(host)
        host.autoresizingMask = [.width, .height]
        contentView = material
        let size = host.fittingSize
        guard size.width > 0, size.height > 0, anchor() != nil else {
            close()
            return
        }
        measuredSize = size
        owner.addChildWindow(self, ordered: .above)
        reposition()
        guard !ended else { return }
        host.frame = material.bounds
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(dismiss), name: NSWindow.willCloseNotification, object: owner)
        center.addObserver(
            self, selector: #selector(dismiss), name: NSApplication.didResignActiveNotification, object: NSApp)
        center.addObserver(
            self, selector: #selector(reposition), name: NSWindow.didChangeScreenNotification, object: owner)
        center.addObserver(
            self, selector: #selector(reposition), name: NSWindow.didMoveNotification, object: owner)
        center.addObserver(
            self, selector: #selector(dismiss), name: NSWindow.didResignMainNotification, object: owner)
        makeKeyAndOrderFront(nil)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown,
        ]) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) == true }
            return handled ? nil : event
        }
    }

    private func resize(to size: CGSize) {
        guard !ended, size.width > 0, size.height > 0, size != measuredSize else { return }
        measuredSize = size
        if parent != nil { reposition() }
    }

    @objc func reposition() {
        guard !ended, let owner = parent else { return }
        guard let rect = anchor(), let screen = owner.screen ?? NSScreen.main else {
            close()
            return
        }
        let next = Self.frame(for: measuredSize, beside: rect, in: screen.visibleFrame, owner: owner.frame)
        if frame != next {
            setFrame(next, display: true)
            invalidateShadow()
        }
    }

    static func frame(for size: CGSize, beside anchor: CGRect, in screen: CGRect, owner: CGRect) -> CGRect {
        let gap = MarkerGeometry.panelGap
        let safe = screen.insetBy(dx: gap, dy: gap)
        let width = min(size.width, safe.width)
        let height = min(size.height, safe.height)
        let right = anchor.maxX + gap
        let left = anchor.minX - gap - width
        let inside = owner.intersection(safe)
        var x = right
        var y = anchor.maxY - height
        if right + width > inside.maxX && left >= inside.minX {
            x = left
        } else if right + width > safe.maxX {
            if left >= safe.minX {
                x = left
            } else {
                x = anchor.midX - width / 2
                let above = anchor.maxY + gap
                y = above + height <= safe.maxY ? above : anchor.minY - gap - height
            }
        }
        return CGRect(
            x: min(max(x, safe.minX), safe.maxX - width).rounded(),
            y: min(max(y, safe.minY), safe.maxY - height).rounded(), width: width, height: height)
    }

    private func handle(_ event: NSEvent) -> Bool {
        if event.type == .keyDown {
            if event.window === self, event.keyCode == 53, (firstResponder as? NSTextView)?.hasMarkedText() != true {
                cancelOperation(nil)
                return true
            }
        } else {
            var source = event.window
            while let window = source {
                if window === self { return false }
                source = window.parent
            }
            close()
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        let owner = parent
        close()
        owner?.makeKey()
    }

    @objc private func dismiss() { close() }

    override func close() {
        guard !ended else { return }
        ended = true
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        NotificationCenter.default.removeObserver(self)
        parent?.removeChildWindow(self)
        super.close()
        didClose(self)
    }
}

private final class MarkerPanelSurface: NSVisualEffectView {
    // AppKit uses this mask for the backdrop and the window's shadow as well as the visible corners.
    private static let roundedMask: NSImage = {
        let radius = MarkerGeometry.panelRadius
        let cap = radius * 2
        let side = 2 * cap + 1
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        image.resizingMode = .stretch
        return image
    }()

    init() {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        maskImage = Self.roundedMask
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = MarkerGeometry.panelRadius
        updateStroke()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStroke()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateStroke()
    }

    private func updateStroke() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 2)
        }
    }
}

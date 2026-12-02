import AppKit
import MindMapCore

enum CanvasStyle {
    static func priorityColors(_ priority: NodePriority, dark: Bool, contrast: Bool) -> (NSColor, NSColor) {
        let pair: (Int, Int) =
            switch (priority, dark) {
            case (.p0, false): (0xb62c40, 0xffffff)
            case (.p1, false): (0xf2bf63, 0x442f09)
            case (.p2, false): (0x32649e, 0xffffff)
            case (.p3, false): (0x5c6470, 0xffffff)
            case (.p0, true): (0xfc96a2, 0x531222)
            case (.p1, true): (0xf5c276, 0x422c09)
            case (.p2, true): (0x91bff4, 0x153453)
            case (.p3, true): (0xb5beca, 0x293441)
            }
        func color(_ rgb: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        return (color(pair.0), contrast ? (pair.1 == 0xffffff ? .white : .black) : color(pair.1))
    }

    static let nodeRadius: CGFloat = 10
    static let rootNodeRadius: CGFloat = 12
    static let noteRadius: CGFloat = 4
    nonisolated static let noteHeaderHeight: CGFloat = 20
    nonisolated static let noteGripSize = CGSize(width: 24, height: 2)
    static let expandedNoteSize = CGSize(width: 600, height: 480)
    static let expandedNoteMargin: CGFloat = 16
    static let expandedNoteBottomInset: CGFloat = 48
    nonisolated static func noteGripFrame(width: CGFloat) -> CGRect {
        CGRect(
            x: (width - noteGripSize.width) / 2, y: (noteHeaderHeight - noteGripSize.height) / 2,
            width: noteGripSize.width, height: noteGripSize.height)
    }

    static let noteCascadeOffset: CGFloat = 20
    static let resourceIconRadius: CGFloat = 6
    static let agentStatusDotSize: CGFloat = 7
    static let agentStatusDotGap: CGFloat = 8
    static let borderWidth: CGFloat = 1
    static let selectedBorderWidth: CGFloat = 1.5
    static let edgeWidth: CGFloat = 1.4
    static let rootEdgeWidth: CGFloat = 2
    static let highlightedEdgeWidth: CGFloat = 2
    static let boundarySidePadding: CGFloat = 12
    static let boundaryTopPadding: CGFloat = 8
    static let boundaryBottomPadding: CGFloat = 4
    static let boundaryNestingGap: CGFloat = 4
    static let boundaryRadius: CGFloat = 12
    static let boundaryTitleInset: CGFloat = 16
    static let boundaryTitleGap: CGFloat = 4
    static let boundaryTitleMaxWidth: CGFloat = 220
    static let boundaryTitleFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let boundaryColor = dynamicColor(
        light: NSColor(srgbRed: 0.52, green: 0.49, blue: 0.65, alpha: 1),
        dark: NSColor(srgbRed: 0.59, green: 0.57, blue: 0.70, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.33, green: 0.30, blue: 0.46, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.79, green: 0.77, blue: 0.90, alpha: 1))
    static let relationshipWidth: CGFloat = 1.5
    static let relationshipDash: [NSNumber] = [4, 4]
    static let relationshipArrowSize: CGFloat = 8
    static let relationshipHitRadius: CGFloat = 6
    static let relationshipHandleDiameter: CGFloat = 8
    static let relationshipLabelGap: CGFloat = 8
    static let relationshipLabelHeight: CGFloat = 20
    static let relationshipLabelMaxWidth: CGFloat = 176
    static let annotationEditorWidth: CGFloat = 176
    static let relationshipLabelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let relationshipColor = dynamicColor(
        light: NSColor(srgbRed: 0.14, green: 0.44, blue: 0.49, alpha: 1),
        dark: NSColor(srgbRed: 0.48, green: 0.78, blue: 0.81, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.06, green: 0.31, blue: 0.35, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.69, green: 0.92, blue: 0.94, alpha: 1))
    static let viewportOverscan: CGFloat = 160
    static let fitPadding: CGFloat = 64
    static let minimumFitPadding: CGFloat = 16
    static let fitPaddingFraction: CGFloat = 0.10
    static let dragThreshold: CGFloat = 4
    static let dropHorizontalReach: CGFloat = 24
    static let dropVerticalReach: CGFloat = 12
    static let dropOutlinePadding: CGFloat = 4
    static let dropOutlineWidth: CGFloat = 2
    static let draggedTopicOpacity: Float = 0.72
    static let cutTopicOpacity: Float = 0.5
    static let unfocusedBranchOpacity: Float = 0.24
    static let dragPanEdge: CGFloat = 36
    static let dragPanSpeed: CGFloat = 680
    static let findBarWidth: CGFloat = 340
    static let findBarCornerRadius: CGFloat = 14
    static let findBarInset: CGFloat = 12
    static let findBarPadding: CGFloat = 12
    static let findRowPadding: CGFloat = 8
    static let findRowCornerRadius: CGFloat = 8
    static let findResultRowHeight: CGFloat = 40
    static let findResultsMaximumHeight: CGFloat = 220
    static let findSelectionOpacity = 0.18
    static let selectionOpacity: CGFloat = 0.08
    static let resourceIconPointSize: CGFloat = 15
    static let activeAgentTintFraction: CGFloat = 0.10
    static let activeAgentDarkTintFraction: CGFloat = 0.18
    static let activeAgentSymbol = "terminal.fill"
    static let activeGitChangesSymbol = "plusminus.circle.fill"
    static let diffAdditionOpacity: Double = 0.14
    static let diffDeletionOpacity: Double = 0.14
    static let diffHunkOpacity: Double = 0.08
    static let gitChangesListMinimumHeight: CGFloat = 88
    static let gitChangesDiffMinimumHeight: CGFloat = 120
    static let gitChangesListDefaultShare: CGFloat = 0.36
    static let agentEditHighlightDuration: Duration = .seconds(6)
    static let agentEditFadeDuration: TimeInterval = 2
    static let agentEditTintFraction: CGFloat = 0.14
    static var agentEditColor: NSColor { .systemGreen }
    static let commandPickerWidth: CGFloat = 264
    static let formWidth: CGFloat = 384
    static let formMaximumBodyHeight: CGFloat = 344
    static let formPadding: CGFloat = 16
    static let formFocusInset: CGFloat = 8
    static let formCompactSpacing: CGFloat = 4
    static let formSpacing: CGFloat = 8
    static let formGroupSpacing: CGFloat = 16
    static let canvasMinimumWidth: CGFloat = 160
    static let terminalMinimumWidth: CGFloat = 192
    static let terminalResizeHandleWidth: CGFloat = 8
    static let terminalResizeStep: CGFloat = 32
    static let editorMinimumHeight: CGFloat = 36
    static let editorMaximumHeight: CGFloat = 240
    static let sidebarMinimumWidth: CGFloat = 180
    static let sidebarIdealWidth: CGFloat = 208
    static let sidebarMaximumWidth: CGFloat = 280
    static let statusHorizontalPadding: CGFloat = 16
    static let statusVerticalPadding: CGFloat = 8
    static let floatingChromeInset: CGFloat = 12
    static let floatingControlSpacing: CGFloat = 4
    static let floatingPillHorizontalPadding: CGFloat = 10
    static let floatingPillVerticalPadding: CGFloat = 6
    static let textDetailScale: CGFloat = 0.22
    static let overviewBranchExtent: CGFloat = 8
    static let disclosureDiameter: CGFloat = 16
    static let disclosureGap: CGFloat = 8
    static let disclosureHitPadding: CGFloat = 4
    static let disclosureGlyphRadius: CGFloat = 3.5
    static let disclosureCountFontSize: CGFloat = 10
    static let disclosureCountPadding: CGFloat = 5
    static let disclosureMaximumWidth = MapMetrics.horizontalGap - disclosureGap - disclosureHitPadding * 2
    static let disclosureCountFont = NSFont.monospacedDigitSystemFont(
        ofSize: disclosureCountFontSize, weight: .semibold)
    static let agentSummaryGap: CGFloat = 8
    static let agentSummaryHeight: CGFloat = 20
    static let agentSummaryPadding: CGFloat = 8
    static let agentSummaryDotSize: CGFloat = 6
    static let agentSummaryDotGap: CGFloat = 5
    static let agentSummaryFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let disclosureDigitWidth = ("0" as NSString).size(withAttributes: [.font: disclosureCountFont]).width

    private static func dynamicColor(
        light: NSColor, dark: NSColor,
        highContrastLight: NSColor? = nil, highContrastDark: NSColor? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua,
                .darkAqua, .aqua,
            ])
            switch match {
            case .accessibilityHighContrastDarkAqua: return highContrastDark ?? dark
            case .accessibilityHighContrastAqua: return highContrastLight ?? light
            case .darkAqua: return dark
            default: return light
            }
        }
    }

    static var isDarkAppearance: Bool {
        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static let canvasBackgroundColor = dynamicColor(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        dark: NSColor(srgbRed: 0.105, green: 0.110, blue: 0.122, alpha: 1),
        highContrastLight: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 1)
    )

    static let cardBackgroundColor = dynamicColor(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        dark: NSColor(srgbRed: 0.155, green: 0.163, blue: 0.182, alpha: 1),
        highContrastLight: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.175, green: 0.183, blue: 0.205, alpha: 1)
    )

    static let notePaperColor = dynamicColor(
        light: NSColor(srgbRed: 1, green: 0.94, blue: 0.72, alpha: 1),
        dark: NSColor(srgbRed: 0.32, green: 0.27, blue: 0.14, alpha: 1),
        highContrastLight: NSColor(srgbRed: 1, green: 0.91, blue: 0.60, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.26, green: 0.21, blue: 0.10, alpha: 1)
    )

    static let cardHoverBackgroundColor = dynamicColor(
        light: NSColor(srgbRed: 0.992, green: 0.994, blue: 0.998, alpha: 1),
        dark: NSColor(srgbRed: 0.184, green: 0.193, blue: 0.216, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.98, green: 0.984, blue: 0.992, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.208, green: 0.218, blue: 0.242, alpha: 1)
    )

    static let leafCardBackgroundColor = dynamicColor(
        light: NSColor(srgbRed: 0.986, green: 0.988, blue: 0.993, alpha: 1),
        dark: NSColor(srgbRed: 0.138, green: 0.145, blue: 0.162, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.98, green: 0.982, blue: 0.988, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.158, green: 0.166, blue: 0.186, alpha: 1)
    )

    static var rootCardBackgroundColor: NSColor {
        let base = cardBackgroundColor
        let fraction: CGFloat = isDarkAppearance ? 0.09 : 0.04
        return base.blended(withFraction: fraction, of: .controlAccentColor) ?? base
    }

    static let cardBorderColor = dynamicColor(
        light: NSColor.black.withAlphaComponent(0.10),
        dark: NSColor.white.withAlphaComponent(0.11),
        highContrastLight: NSColor.black.withAlphaComponent(0.28),
        highContrastDark: NSColor.white.withAlphaComponent(0.28)
    )

    static let leafCardBorderColor = dynamicColor(
        light: NSColor.black.withAlphaComponent(0.085),
        dark: NSColor.white.withAlphaComponent(0.085),
        highContrastLight: NSColor.black.withAlphaComponent(0.24),
        highContrastDark: NSColor.white.withAlphaComponent(0.24)
    )

    static let cardHoverBorderColor = dynamicColor(
        light: NSColor.black.withAlphaComponent(0.20),
        dark: NSColor.white.withAlphaComponent(0.24),
        highContrastLight: NSColor.black.withAlphaComponent(0.42),
        highContrastDark: NSColor.white.withAlphaComponent(0.45)
    )

    static var rootCardBorderColor: NSColor {
        NSColor.controlAccentColor.withAlphaComponent(isDarkAppearance ? 0.42 : 0.30)
    }

    static let edgeColor = dynamicColor(
        light: NSColor.black.withAlphaComponent(0.16),
        dark: NSColor.white.withAlphaComponent(0.18),
        highContrastLight: NSColor.black.withAlphaComponent(0.32),
        highContrastDark: NSColor.white.withAlphaComponent(0.34)
    )

    static let rootEdgeColor = dynamicColor(
        light: NSColor.black.withAlphaComponent(0.24),
        dark: NSColor.white.withAlphaComponent(0.27),
        highContrastLight: NSColor.black.withAlphaComponent(0.42),
        highContrastDark: NSColor.white.withAlphaComponent(0.44)
    )

    static var highlightedEdgeColor: NSColor {
        NSColor.controlAccentColor.withAlphaComponent(isDarkAppearance ? 0.85 : 0.75)
    }

    static func resourceIconPalette(for kind: NodeKind, isActivePane: Bool) -> (symbol: NSColor, tile: NSColor) {
        if isActivePane {
            let activeTileAlpha: CGFloat = isDarkAppearance ? 0.28 : 0.16
            return (.controlAccentColor, NSColor.controlAccentColor.withAlphaComponent(activeTileAlpha))
        }
        let tileAlpha: CGFloat = isDarkAppearance ? 0.22 : 0.12
        switch kind {
        case .project:
            return (.systemBlue, NSColor.systemBlue.withAlphaComponent(tileAlpha))
        case .worktree:
            return (.systemIndigo, NSColor.systemIndigo.withAlphaComponent(tileAlpha))
        case .agent:
            return (.controlAccentColor, NSColor.controlAccentColor.withAlphaComponent(tileAlpha))
        case .gitChanges:
            return (.systemOrange, NSColor.systemOrange.withAlphaComponent(tileAlpha))
        case .text, .note:
            return (.labelColor, .tertiarySystemFill)
        }
    }

    static func agentStatusColor(for state: AgentRun.State) -> NSColor {
        switch state {
        case .starting, .running: .systemGreen
        case .failed: .systemRed
        case .interrupted, .stopping, .interrupting: .systemOrange
        case .stopped, .exited: .tertiaryLabelColor
        }
    }

    static func disclosureFrame(for topic: CGRect, hiddenCount: Int = 0, side: BranchSide = .right) -> CGRect {
        let width =
            hiddenCount > 0
            ? min(
                disclosureMaximumWidth,
                max(
                    disclosureDiameter,
                    ceil(CGFloat(String(hiddenCount).count) * disclosureDigitWidth + disclosureCountPadding * 2)))
            : disclosureDiameter
        return CGRect(
            x: side == .left ? topic.minX - disclosureGap - width : topic.maxX + disclosureGap,
            y: topic.midY - disclosureDiameter / 2,
            width: width, height: disclosureDiameter)
    }

    static func disclosureHitFrame(for topic: CGRect, hiddenCount: Int = 0, side: BranchSide = .right) -> CGRect {
        disclosureFrame(for: topic, hiddenCount: hiddenCount, side: side).insetBy(
            dx: -disclosureHitPadding, dy: -disclosureHitPadding)
    }

    static func agentSummaryFrame(for topic: CGRect, hiddenCount: Int, width: CGFloat, side: BranchSide = .right)
        -> CGRect
    {
        let disclosure = disclosureFrame(for: topic, hiddenCount: hiddenCount, side: side)
        return CGRect(
            x: side == .left ? disclosure.minX - agentSummaryGap - width : disclosure.maxX + agentSummaryGap,
            y: topic.midY - agentSummaryHeight / 2,
            width: width, height: agentSummaryHeight)
    }

    static func dragPanVelocity(at point: CGPoint, in viewport: CGRect) -> CGVector {
        guard viewport.contains(point) else { return .zero }
        func velocity(at position: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
            let edge = min(dragPanEdge, (maximum - minimum) / 3)
            guard edge > 0 else { return 0 }
            let start = max(0, 1 - (position - minimum) / edge)
            let end = max(0, 1 - (maximum - position) / edge)
            return (start * start - end * end) * dragPanSpeed
        }
        return CGVector(
            dx: velocity(at: point.x, minimum: viewport.minX, maximum: viewport.maxX),
            dy: velocity(at: point.y, minimum: viewport.minY, maximum: viewport.maxY))
    }

    static func font(root: Bool) -> NSFont {
        .systemFont(
            ofSize: root ? MapMetrics.rootFontSize : MapMetrics.fontSize,
            weight: root ? .semibold : .regular)
    }

    static func font(depth: Int, kind: NodeKind = .text) -> NSFont {
        if kind == .note { return font(root: false) }
        if kind.isResource { return resourceTitleFont }
        switch depth {
        case 0: return font(root: true)
        case 1: return .systemFont(ofSize: MapMetrics.fontSize, weight: .medium)
        default: return font(root: false)
        }
    }

    static var resourceTitleFont: NSFont {
        .systemFont(ofSize: MapMetrics.fontSize, weight: .semibold)
    }

    static func nodeCornerRadius(root: Bool, kind: NodeKind) -> CGFloat {
        if kind == .note { return noteRadius }
        return root && kind == .text ? rootNodeRadius : nodeRadius
    }

    static var activeAgentBackground: NSColor {
        let background = cardBackgroundColor
        let fraction = isDarkAppearance ? activeAgentDarkTintFraction : activeAgentTintFraction
        return background.blended(withFraction: fraction, of: .controlAccentColor) ?? background
    }

    static func symbolImage(
        named name: String, color: NSColor, size: CGFloat, pointSize: CGFloat, contentsScale: CGFloat
    ) -> CGImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            .applying(.preferringMonochrome())
        guard
            let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
        else { return nil }

        let pixels = Int(ceil(size * contentsScale))
        guard
            let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let scale = CGFloat(pixels) / size
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        symbol.draw(
            in: CGRect(
                x: (size - symbol.size.width) / 2, y: (size - symbol.size.height) / 2,
                width: symbol.size.width, height: symbol.size.height))
        context.setBlendMode(.sourceIn)
        context.setFillColor(color.cgColor)
        context.fill(CGRect(origin: .zero, size: CGSize(width: size, height: size)))
        return context.makeImage()
    }

    static func contextMenuImage(named name: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        // AppKit hides symbol images by default on macOS 27. Template images remain visible with the macOS 26 SDK.
        let image = NSImage(size: symbol.size, flipped: false) { bounds in
            symbol.draw(in: bounds)
            return true
        }
        image.isTemplate = true
        return image
    }

    static func zoomLabel(for scale: CGFloat) -> String {
        let percent = scale * 100
        if percent >= 10 { return "\(Int(percent.rounded()))%" }
        if percent >= 1 { return String(format: "%.1f%%", percent) }
        if percent >= 0.1 { return String(format: "%.2f%%", percent) }
        return String(format: "%.3g%%", percent)
    }
}

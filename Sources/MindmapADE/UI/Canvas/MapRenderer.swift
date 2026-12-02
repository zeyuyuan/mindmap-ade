import AppKit
import BlockDocuments
import MindMapCore
import QuartzCore

struct MapDragPreview {
    let topLevelIDs: Set<UUID>
    let rootIDs: Set<UUID>
    let movedIDs: Set<UUID>
    let offset: CGSize
}

enum MapDropIndicator {
    case child(CGRect, radius: CGFloat)
    case sibling(CGRect)
}

final class TopicLayer {
    private static let agentEditFadeKey = "recentAgentEdit"
    let layer = CALayer()
    private let text = TopicTextRenderer()
    private var iconLayer: CALayer?
    private var agentStatusDot: CALayer?
    private var agentEditDeadline: ContinuousClock.Instant?
    private var agentEditTint: CGColor?
    private var detailRenderer: TopicTextRenderer?
    private var previousDetail: String?
    private var previousDetailColor: CGColor?
    private var previousDetailIsGitChanges = false
    private var attributedDetail = NSAttributedString(string: "")
    private let disclosureLayer = CAShapeLayer()
    private let disclosureGlyph = CAShapeLayer()
    private let disclosureCount = TopicTextRenderer()
    private var previousText: String?
    private var previousDocument: BlockDocument?
    private var markerDecoration: MarkerDecoration?
    private var noteGrip: CALayer?
    private var previousDepth = -1
    private var previousKind: NodeKind?
    private var previousColor: CGColor?
    private var attributedTitle = NSAttributedString(string: "")
    private var previousCount = -1
    private var previousCountColor: CGColor?
    private var attributedCount = NSAttributedString(string: "")
    private var agentSummaryText: TopicTextRenderer?
    private var agentSummaryDot: CALayer?
    private var previousShadowBounds = CGRect.zero
    private var previousShadowRadius: CGFloat = -1

    init() {
        layer.anchorPoint = .zero
        layer.cornerRadius = CanvasStyle.nodeRadius
        layer.cornerCurve = .continuous
        disclosureLayer.lineWidth = CanvasStyle.borderWidth
        disclosureGlyph.fillColor = nil
        disclosureGlyph.lineWidth = CanvasStyle.edgeWidth
        disclosureGlyph.lineCap = .round
        layer.addSublayer(text.layer)
        layer.addSublayer(disclosureLayer)
        layer.addSublayer(disclosureGlyph)
        disclosureLayer.addSublayer(disclosureCount.layer)
    }

    func displayTitleIfNeeded() {
        if !text.layer.isHidden { text.layer.displayIfNeeded() }
    }

    func configure(
        node: MapNode, depth: Int, descendantCount: Int, isCollapsed: Bool, selected: Bool,
        isHovered: Bool, showsExpandedDisclosure: Bool, isDisclosureHovered: Bool,
        scale: CGFloat, contentsScale: CGFloat, runtimeDetail: String?, resourceIcon: CGImage?,
        resourceTileColor: CGColor?, isEditingTitle: Bool,
        agentRunState: AgentRun.State?, agentSummary: AgentBranchSummary?, side: BranchSide = .right
    ) {
        let title = node.title
        let detail = runtimeDetail ?? node.detail
        let kind = node.content.kind
        let isResource = kind.isResource
        let isNote = kind == .note
        let root = depth == 0
        let radius = CanvasStyle.nodeCornerRadius(root: root, kind: kind)
        if layer.cornerRadius != radius { layer.cornerRadius = radius }

        let bounds = layer.bounds
        let hidesText = scale < CanvasStyle.textDetailScale
        var contentHeight = bounds.height
        let showsMarkers = kind.supportsMarkers && !hidesText && (!isEditingTitle || isResource)
        if markerDecoration != nil || (!node.markers.isEmpty && showsMarkers) {
            let decoration = markerDecoration ?? MarkerDecoration()
            contentHeight = decoration.update(
                in: layer, markers: showsMarkers ? node.markers : NodeMarkers(),
                size: bounds.size, kind: kind, scale: contentsScale)
            markerDecoration = decoration
        }
        let placeholder =
            !isResource && node.text.isEmpty && (node.document?.blocks.first?.kind ?? .paragraph) == .paragraph
        let foreground = (placeholder ? NSColor.secondaryLabelColor : .labelColor).cgColor
        let showsAgentDot = kind == .agent && agentRunState != nil && !hidesText
        let afterMarkers = MapMetrics.horizontalPadding + MarkerGeometry.leadingInset(node.markers, kind: kind)
        let textX =
            isNote ? DocumentPresentation.gutter : afterMarkers + (isResource ? MapMetrics.resourceIconInset : 0)
        let statusTrailingInset: CGFloat =
            showsAgentDot ? CanvasStyle.agentStatusDotSize + CanvasStyle.agentStatusDotGap : 0
        let trailingPadding =
            (isNote
                ? DocumentPresentation.gutter
                : (isResource ? MapMetrics.horizontalPadding : MapMetrics.textTrailingPadding(at: contentHeight)))
            + statusTrailingInset
        let textWidth = max(1, bounds.width - textX - trailingPadding)
        let noteHeader = isNote ? CanvasStyle.noteHeaderHeight : 0
        let titleHeight =
            isResource
            ? contentHeight - MapMetrics.resourceDetailHeight - MapMetrics.verticalPadding * 2
            : contentHeight - noteHeader
        text.layer.isHidden = hidesText || isEditingTitle
        if !text.layer.isHidden {
            if previousText != title || previousDepth != depth || previousKind != kind
                || previousColor != foreground || previousDocument != node.document
            {
                if isNote && !placeholder {
                    let limit = DocumentPresentation.previewCharacterLimit
                    let document = node.document ?? BlockDocument(plainText: String(node.text.prefix(limit)))
                    attributedTitle = DocumentPresentation.attributed(document, previewLimit: limit)
                } else {
                    attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [
                            .font: CanvasStyle.font(depth: depth, kind: kind),
                            .foregroundColor: NSColor(cgColor: foreground) ?? .labelColor,
                        ])
                }
                previousText = title
                previousDepth = depth
                previousKind = kind
                previousColor = foreground
                previousDocument = node.document
            }
            text.configure(
                attributedTitle, size: CGSize(width: textWidth, height: titleHeight),
                contentsScale: contentsScale,
                padding: CGSize(width: textX, height: isResource ? 0 : MapMetrics.verticalPadding),
                alignment: isResource ? .centered : (isNote ? .top : .topic))
            if isNote { text.layer.frame.origin.y = noteHeader }
        }
        let showsGrip = isNote && !hidesText && !isEditingTitle
        if showsGrip {
            let grip = noteGrip ?? CALayer()
            if noteGrip == nil {
                layer.addSublayer(grip)
                noteGrip = grip
                grip.cornerRadius = CanvasStyle.noteGripSize.height / 2
            }
            grip.frame = CanvasStyle.noteGripFrame(width: bounds.width)
            grip.backgroundColor = NSColor.tertiaryLabelColor.cgColor
        }
        noteGrip?.isHidden = !showsGrip

        configureIcon(resourceIcon, tileColor: resourceTileColor, x: afterMarkers, contentHeight: contentHeight)
        configureAgentStatusDot(showsAgentDot ? agentRunState : nil)

        if isResource {
            text.layer.frame.origin.y = detail == nil ? (contentHeight - titleHeight) / 2 : MapMetrics.verticalPadding
        }
        if let detail {
            let renderer = detailRenderer ?? TopicTextRenderer()
            if detailRenderer == nil {
                layer.addSublayer(renderer.layer)
                detailRenderer = renderer
            }
            let color = NSColor.secondaryLabelColor.cgColor
            let isGitChanges = kind == .gitChanges
            if previousDetail != detail || previousDetailColor != color || previousDetailIsGitChanges != isGitChanges {
                attributedDetail = Self.makeAttributedDetail(detail, isGitChanges: isGitChanges)
                previousDetail = detail
                previousDetailColor = color
                previousDetailIsGitChanges = isGitChanges
            }
            let detailWidth = max(1, bounds.width - textX - MapMetrics.horizontalPadding)
            renderer.configure(
                attributedDetail, size: CGSize(width: detailWidth, height: MapMetrics.resourceDetailHeight),
                contentsScale: contentsScale, padding: CGSize(width: textX, height: 0))
            renderer.layer.frame.origin.y = MapMetrics.verticalPadding + titleHeight
            renderer.layer.isHidden = hidesText
        } else {
            detailRenderer?.layer.isHidden = true
        }

        let borderColor: NSColor
        if selected {
            borderColor = .controlAccentColor
        } else if isHovered {
            borderColor = CanvasStyle.cardHoverBorderColor
        } else if root && kind == .text {
            borderColor = CanvasStyle.rootCardBorderColor
        } else if depth >= 2 && !isResource {
            borderColor = CanvasStyle.leafCardBorderColor
        } else {
            borderColor = CanvasStyle.cardBorderColor
        }
        layer.borderColor = borderColor.cgColor
        layer.borderWidth =
            isEditingTitle && !isResource
            ? 0 : (selected ? CanvasStyle.selectedBorderWidth : CanvasStyle.borderWidth) / max(scale, 0.5)

        configureElevation(
            bounds: bounds, radius: radius, depth: depth, isResource: isResource,
            isHovered: isHovered, hidden: hidesText || (isEditingTitle && !isResource))

        let hasChildren = !node.children.isEmpty
        let showsDisclosure = hasChildren && !hidesText && (isCollapsed || showsExpandedDisclosure)
        disclosureLayer.isHidden = !showsDisclosure
        disclosureGlyph.isHidden = !showsDisclosure || isCollapsed
        disclosureCount.layer.isHidden = !showsDisclosure || !isCollapsed

        let disclosureFill: NSColor
        let disclosureStroke: NSColor
        let disclosureForeground: NSColor
        if isDisclosureHovered {
            disclosureFill =
                CanvasStyle.cardBackgroundColor.blended(withFraction: 0.14, of: .controlAccentColor)
                ?? CanvasStyle.cardBackgroundColor
            disclosureStroke = .controlAccentColor
            disclosureForeground = .controlAccentColor
        } else {
            disclosureFill = CanvasStyle.cardBackgroundColor
            disclosureStroke = CanvasStyle.cardBorderColor
            disclosureForeground = .secondaryLabelColor
        }
        disclosureLayer.fillColor = disclosureFill.cgColor
        disclosureLayer.strokeColor = disclosureStroke.cgColor
        disclosureGlyph.strokeColor = disclosureForeground.cgColor
        if showsDisclosure {
            let frame = CanvasStyle.disclosureFrame(
                for: bounds, hiddenCount: isCollapsed ? descendantCount : 0, side: side)
            disclosureLayer.frame = frame
            disclosureGlyph.frame = frame
            disclosureLayer.path = CGPath(
                roundedRect: disclosureLayer.bounds,
                cornerWidth: CanvasStyle.disclosureDiameter / 2, cornerHeight: CanvasStyle.disclosureDiameter / 2,
                transform: nil)
            let center = CGPoint(x: frame.width / 2, y: frame.height / 2)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center.x - CanvasStyle.disclosureGlyphRadius, y: center.y))
            path.addLine(to: CGPoint(x: center.x + CanvasStyle.disclosureGlyphRadius, y: center.y))
            if isCollapsed {
                let countColor = disclosureForeground.cgColor
                if previousCount != descendantCount || previousCountColor != countColor {
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.alignment = .center
                    let resolvedCountColor = NSColor(cgColor: countColor) ?? disclosureForeground
                    attributedCount = NSAttributedString(
                        string: String(descendantCount),
                        attributes: [
                            .font: CanvasStyle.disclosureCountFont,
                            .foregroundColor: resolvedCountColor,
                            .paragraphStyle: paragraph,
                        ])
                    previousCount = descendantCount
                    previousCountColor = countColor
                }
                disclosureCount.configure(
                    attributedCount,
                    size: CGSize(width: frame.width - CanvasStyle.disclosureCountPadding * 2, height: frame.height),
                    contentsScale: contentsScale,
                    padding: CGSize(width: CanvasStyle.disclosureCountPadding, height: 0))
            }
            disclosureGlyph.path = path
        }
        configureAgentSummary(
            !hasChildren || hidesText || !isCollapsed ? nil : agentSummary, hiddenCount: descendantCount,
            contentsScale: contentsScale, side: side)
    }

    private static func makeAttributedDetail(_ detail: String, isGitChanges: Bool) -> NSAttributedString {
        let baseFont = NSFont.systemFont(ofSize: 11)
        let resolvedSecondary = NSColor(cgColor: NSColor.secondaryLabelColor.cgColor) ?? .secondaryLabelColor
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: resolvedSecondary,
        ]
        guard isGitChanges else { return NSAttributedString(string: detail, attributes: baseAttributes) }

        let attributed = NSMutableAttributedString(string: detail, attributes: baseAttributes)
        let mediumFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let resolvedGreen = NSColor(cgColor: NSColor.systemGreen.cgColor) ?? .systemGreen
        let resolvedRed = NSColor(cgColor: NSColor.systemRed.cgColor) ?? .systemRed
        let nsString = detail as NSString
        var index = detail.startIndex
        while index < detail.endIndex {
            let char = detail[index]
            if char == "+" || char == "-" {
                let next = detail.index(after: index)
                var end = next
                while end < detail.endIndex, detail[end].isASCII && detail[end].isNumber {
                    end = detail.index(after: end)
                }
                let startsAtBoundary = index == detail.startIndex || detail[detail.index(before: index)] == " "
                let endsAtBoundary = end == detail.endIndex || detail[end] == " " || detail[end] == ","
                if end > next && startsAtBoundary && endsAtBoundary {
                    let range = NSRange(index..<end, in: detail)
                    if range.location + range.length <= nsString.length {
                        let color = char == "+" ? resolvedGreen : resolvedRed
                        attributed.addAttributes([.foregroundColor: color, .font: mediumFont], range: range)
                    }
                    index = end
                    continue
                }
            }
            index = detail.index(after: index)
        }
        return attributed
    }

    private func configureElevation(
        bounds: CGRect, radius: CGFloat, depth: Int, isResource: Bool,
        isHovered: Bool, hidden: Bool
    ) {
        if hidden {
            layer.shadowOpacity = 0
            return
        }
        if previousShadowBounds != bounds || previousShadowRadius != radius {
            layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
            previousShadowBounds = bounds
            previousShadowRadius = radius
        }
        let isDark = CanvasStyle.isDarkAppearance
        layer.shadowColor = NSColor.black.cgColor
        if isHovered {
            layer.shadowOpacity = isDark ? 0.36 : 0.12
            layer.shadowRadius = 7
            layer.shadowOffset = CGSize(width: 0, height: -2.5)
        } else if depth == 0 && !isResource {
            layer.shadowOpacity = isDark ? 0.34 : 0.09
            layer.shadowRadius = 6
            layer.shadowOffset = CGSize(width: 0, height: -2)
        } else if depth <= 1 || isResource {
            layer.shadowOpacity = isDark ? 0.28 : 0.07
            layer.shadowRadius = 4
            layer.shadowOffset = CGSize(width: 0, height: -1.5)
        } else {
            layer.shadowOpacity = isDark ? 0.20 : 0.045
            layer.shadowRadius = 2.5
            layer.shadowOffset = CGSize(width: 0, height: -1)
        }
    }

    private func configureAgentStatusDot(_ state: AgentRun.State?) {
        guard let state else {
            agentStatusDot?.isHidden = true
            return
        }
        let dot = agentStatusDot ?? CALayer()
        if agentStatusDot == nil {
            layer.addSublayer(dot)
            agentStatusDot = dot
        }
        let size = CanvasStyle.agentStatusDotSize
        let color = CanvasStyle.agentStatusColor(for: state)
        dot.frame = CGRect(
            x: layer.bounds.width - MapMetrics.horizontalPadding - size,
            y: MapMetrics.verticalPadding + 5,
            width: size, height: size)
        dot.cornerRadius = size / 2
        dot.backgroundColor = color.cgColor
        if state.isActive {
            dot.shadowColor = color.cgColor
            dot.shadowOpacity = 0.65
            dot.shadowRadius = 3
            dot.shadowOffset = .zero
        } else {
            dot.shadowOpacity = 0
        }
        dot.isHidden = false
    }

    private func configureAgentSummary(
        _ summary: AgentBranchSummary?, hiddenCount: Int, contentsScale: CGFloat, side: BranchSide
    ) {
        guard let summary else {
            agentSummaryText?.layer.superlayer?.isHidden = true
            return
        }
        let text = agentSummaryText ?? TopicTextRenderer()
        if agentSummaryText == nil {
            let badge = CALayer()
            badge.cornerRadius = CanvasStyle.agentSummaryHeight / 2
            badge.cornerCurve = .continuous
            badge.borderWidth = CanvasStyle.borderWidth
            let dot = CALayer()
            dot.cornerRadius = CanvasStyle.agentSummaryDotSize / 2
            badge.addSublayer(dot)
            badge.addSublayer(text.layer)
            layer.addSublayer(badge)
            agentSummaryDot = dot
            agentSummaryText = text
        }
        guard let badge = text.layer.superlayer else { return }
        let padding = CanvasStyle.agentSummaryPadding
        let dotSize = CanvasStyle.agentSummaryDotSize
        let dotInset = dotSize + CanvasStyle.agentSummaryDotGap
        let toneColor: NSColor
        switch summary.tone {
        case .active: toneColor = .systemGreen
        case .failed: toneColor = .systemRed
        case .interrupted: toneColor = .systemOrange
        }
        badge.isHidden = false
        badge.frame = CanvasStyle.agentSummaryFrame(
            for: layer.bounds, hiddenCount: hiddenCount, width: summary.width, side: side)
        badge.backgroundColor =
            (CanvasStyle.cardBackgroundColor.blended(
                withFraction: CanvasStyle.isDarkAppearance ? 0.14 : 0.08, of: toneColor)
            ?? CanvasStyle.cardBackgroundColor).cgColor
        badge.borderColor = toneColor.withAlphaComponent(CanvasStyle.isDarkAppearance ? 0.45 : 0.35).cgColor
        agentSummaryDot?.frame = CGRect(
            x: padding, y: (badge.bounds.height - dotSize) / 2, width: dotSize, height: dotSize)
        agentSummaryDot?.backgroundColor = toneColor.cgColor
        let resolvedLabelColor = NSColor(cgColor: NSColor.labelColor.cgColor) ?? .labelColor
        text.configure(
            NSAttributedString(
                string: summary.label,
                attributes: [.font: CanvasStyle.agentSummaryFont, .foregroundColor: resolvedLabelColor]),
            size: CGSize(width: max(1, badge.bounds.width - padding * 2 - dotInset), height: badge.bounds.height),
            contentsScale: contentsScale, padding: CGSize(width: padding + dotInset, height: 0))
    }

    func configureBackground(
        showsCard: Bool, depth: Int, kind: NodeKind, isHovered: Bool, isActiveAgent: Bool,
        editDeadline: ContinuousClock.Instant?, now: ContinuousClock.Instant
    ) {
        let background: NSColor
        if kind == .note {
            background = CanvasStyle.notePaperColor
        } else if isActiveAgent {
            background = CanvasStyle.activeAgentBackground
        } else if isHovered {
            background = CanvasStyle.cardHoverBackgroundColor
        } else if depth == 0 && kind == .text {
            background = CanvasStyle.rootCardBackgroundColor
        } else if depth >= 2 && kind == .text {
            background = CanvasStyle.leafCardBackgroundColor
        } else {
            background = CanvasStyle.cardBackgroundColor
        }
        let normalColor = showsCard ? background.cgColor : nil
        if layer.backgroundColor != normalColor { layer.backgroundColor = normalColor }
        guard showsCard, let editDeadline, editDeadline > now else {
            if agentEditDeadline != nil {
                layer.removeAnimation(forKey: Self.agentEditFadeKey)
                agentEditDeadline = nil
                agentEditTint = nil
            }
            return
        }
        let tint = background.blended(withFraction: CanvasStyle.agentEditTintFraction, of: CanvasStyle.agentEditColor)
        let tintColor = (tint ?? background).cgColor
        guard
            editDeadline != agentEditDeadline || tintColor != agentEditTint
                || layer.animation(forKey: Self.agentEditFadeKey) == nil
        else { return }
        agentEditDeadline = editDeadline
        agentEditTint = tintColor

        // Anchor the fade to the edit, so a redraw or a recycled layer can join it at the right point.
        let remaining = now.duration(to: editDeadline).components
        let remainingSeconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let duration = CanvasStyle.agentEditFadeDuration
        let animation = CABasicAnimation(keyPath: "backgroundColor")
        animation.fromValue = tintColor
        animation.toValue = normalColor
        animation.duration = duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + remainingSeconds - duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.fillMode = .backwards
        layer.add(animation, forKey: Self.agentEditFadeKey)
    }

    private func configureIcon(_ image: CGImage?, tileColor: CGColor?, x: CGFloat, contentHeight: CGFloat) {
        guard let image else {
            iconLayer?.isHidden = true
            return
        }
        let icon = iconLayer ?? CALayer()
        if iconLayer == nil {
            icon.cornerRadius = CanvasStyle.resourceIconRadius
            icon.cornerCurve = .continuous
            layer.addSublayer(icon)
            iconLayer = icon
        }
        let size = MapMetrics.resourceIconSize
        icon.frame = CGRect(
            x: x, y: (contentHeight - size) / 2, width: size, height: size)
        icon.backgroundColor = tileColor ?? NSColor.tertiarySystemFill.cgColor
        if icon.contents as AnyObject? !== image { icon.contents = image }
        icon.isHidden = false
    }
}

final class MapRenderer {
    private struct EdgeGeometry: Equatable {
        let start: CGPoint
        let end: CGPoint
    }
    private enum EdgeTier: Hashable {
        case standard
        case root
        case highlighted
    }
    private struct EdgeGroup: Hashable {
        let rootID: UUID
        let dimmed: Bool
        let tier: EdgeTier
    }
    private struct BatchKey: Hashable {
        let group: EdgeGroup
        let index: Int
    }
    private struct EdgePair: Hashable {
        let parent: UUID
        let child: UUID
    }
    private struct IconCacheKey: Hashable {
        let kind: NodeKind
        let isActivePane: Bool
    }
    private final class ConnectorBatch {
        let layer = CAShapeLayer()
        private var geometry: [EdgeGeometry] = []

        init() {
            layer.fillColor = nil
            layer.lineCap = .round
            layer.lineJoin = .round
        }

        func update(_ segments: ArraySlice<EdgeGeometry>, color: CGColor, width: CGFloat) {
            layer.strokeColor = color
            layer.lineWidth = width
            guard !segments.elementsEqual(geometry) else { return }
            let path = CGMutablePath()
            for segment in segments {
                let dx = segment.end.x - segment.start.x
                let control1 = CGPoint(x: segment.start.x + dx * 0.48, y: segment.start.y)
                let control2 = CGPoint(x: segment.end.x - dx * 0.52, y: segment.end.y)
                path.move(to: segment.start)
                path.addCurve(to: segment.end, control1: control1, control2: control2)
            }
            layer.path = path
            geometry = Array(segments)
        }
    }
    // Bound layer count while retaining curved paths and caching batches across camera updates.
    private let edgesPerBatch = 256
    private let world = CALayer()
    let relationships = RelationshipRenderer()
    let boundaries = BoundaryRenderer()
    private let marquee = CAShapeLayer()
    private let dropIndicator = CAShapeLayer()
    private let relationshipHandle = CAShapeLayer()
    private var trees: [UUID: CALayer] = [:]
    private var topics: [UUID: TopicLayer] = [:]
    private var connectorBatches: [BatchKey: ConnectorBatch] = [:]
    private var reusableTopics: [TopicLayer] = []
    private var resourceIconImages: [IconCacheKey: CGImage] = [:]
    private var resourceIconScale: CGFloat = 0
    private var resourceIconAppearanceKey = ""

    init(layer: CALayer) {
        world.anchorPoint = .zero
        layer.addSublayer(world)
        relationships.layer.zPosition = -2
        boundaries.layer.zPosition = -3
        for overlay in [marquee, dropIndicator] {
            overlay.fillColor = NSColor.controlAccentColor.withAlphaComponent(CanvasStyle.selectionOpacity).cgColor
            overlay.strokeColor = NSColor.controlAccentColor.cgColor
            overlay.lineWidth = CanvasStyle.borderWidth
            overlay.zPosition = 10
            layer.addSublayer(overlay)
        }
        dropIndicator.lineWidth = CanvasStyle.dropOutlineWidth
        dropIndicator.lineCap = .round
        relationshipHandle.zPosition = 11
        layer.addSublayer(relationshipHandle)
    }

    private func resourceIcons(contentsScale: CGFloat) -> [IconCacheKey: CGImage] {
        let appearance = NSAppearance.currentDrawing().name.rawValue
        let accentComponents = NSColor.controlAccentColor.usingColorSpace(.sRGB)?.description ?? ""
        let cacheKey = "\(appearance)|\(accentComponents)"
        if resourceIconScale != contentsScale || resourceIconAppearanceKey != cacheKey {
            resourceIconScale = contentsScale
            resourceIconAppearanceKey = cacheKey
            resourceIconImages.removeAll(keepingCapacity: true)
            for kind in NodeKind.allCases where kind.isResource {
                for isActivePane in [false, true] {
                    if isActivePane && kind != .agent && kind != .gitChanges { continue }
                    let symbol: String
                    if isActivePane {
                        symbol =
                            kind == .gitChanges ? CanvasStyle.activeGitChangesSymbol : CanvasStyle.activeAgentSymbol
                    } else {
                        symbol = kind.symbol
                    }
                    let palette = CanvasStyle.resourceIconPalette(for: kind, isActivePane: isActivePane)
                    if let image = CanvasStyle.symbolImage(
                        named: symbol, color: palette.symbol, size: MapMetrics.resourceIconSize,
                        pointSize: CanvasStyle.resourceIconPointSize, contentsScale: contentsScale)
                    {
                        resourceIconImages[IconCacheKey(kind: kind, isActivePane: isActivePane)] = image
                    }
                }
            }
        }
        return resourceIconImages
    }

    func displayTitleIfNeeded(for id: UUID) {
        topics[id]?.displayTitleIfNeeded()
    }

    func render(
        board: MindMapBoard, layout: MapLayout, camera: MapCamera, viewport: CGRect,
        selection: Set<UUID>, backingScale: CGFloat, drag: MapDragPreview? = nil,
        runtimeDetails: [UUID: String] = [:], editingTitleIDs: Set<UUID> = [], activePaneNodeID: UUID? = nil,
        agentEditedTopics: [UUID: ContinuousClock.Instant] = [:], focusedTopics: Set<UUID>? = nil,
        cutTopics: Set<UUID> = [],
        agentSummaries: [UUID: AgentBranchSummary] = [:],
        hoveredNodeID: UUID? = nil, hoveredDisclosureID: UUID? = nil,
        agentRunStates: [UUID: AgentRun.State] = [:], selectedRelationship: UUID? = nil, selectedBoundary: UUID? = nil,
        revision: Int? = nil
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        world.position = camera.translation
        world.setAffineTransform(CGAffineTransform(scaleX: camera.scale, y: camera.scale))

        let query = camera.worldRect(
            viewport.insetBy(dx: -CanvasStyle.viewportOverscan, dy: -CanvasStyle.viewportOverscan))
        if board.boundaries.isEmpty {
            boundaries.layer.removeFromSuperlayer()
        } else if boundaries.layer.superlayer == nil {
            world.addSublayer(boundaries.layer)
        }
        boundaries.update(
            board: board, revision: revision, layout: layout, query: query, drag: drag,
            selected: selectedBoundary, focused: focusedTopics, summaries: agentSummaries, scale: camera.scale,
            backing: backingScale)
        if board.relationships.isEmpty {
            relationships.layer.removeFromSuperlayer()
        } else if relationships.layer.superlayer == nil {
            world.addSublayer(relationships.layer)
        }
        relationships.update(
            board: board, revision: revision, layout: layout, query: query, drag: drag, selected: selectedRelationship,
            focused: focusedTopics, scale: camera.scale, backing: backingScale)
        let minimumExtent =
            camera.scale < CanvasStyle.textDetailScale ? CanvasStyle.overviewBranchExtent / camera.scale : 0
        var visible = Set(layout.visibleNodes(in: query, minimumSubtreeExtent: minimumExtent))
        if let drag {
            visible.subtract(drag.movedIDs)
            let movedQuery = query.offsetBy(dx: -drag.offset.width, dy: -drag.offset.height)
            visible.formUnion(
                layout.visibleNodes(in: movedQuery, minimumSubtreeExtent: minimumExtent).filter {
                    drag.movedIDs.contains($0)
                })
        }
        for id in Set(topics.keys).subtracting(visible) {
            if let topic = topics.removeValue(forKey: id) {
                topic.layer.removeFromSuperlayer()
                if reusableTopics.count < 256 { reusableTopics.append(topic) }
            }
        }
        let rootIndex = Dictionary(uniqueKeysWithValues: layout.roots.map { ($0.id, $0.position) })
        for (index, root) in layout.roots.enumerated() {
            let tree =
                trees[root.id]
                ?? {
                    let value = CALayer()
                    value.anchorPoint = .zero
                    world.addSublayer(value)
                    trees[root.id] = value
                    return value
                }()
            tree.position = CGPoint(
                x: root.position.x + (drag?.rootIDs.contains(root.id) == true ? drag?.offset.width ?? 0 : 0),
                y: root.position.y + (drag?.rootIDs.contains(root.id) == true ? drag?.offset.height ?? 0 : 0)
            )
            tree.zPosition = CGFloat(drag?.rootIDs.contains(root.id) == true ? layout.roots.count + index : index)
        }
        for id in Array(trees.keys) where rootIndex[id] == nil {
            trees.removeValue(forKey: id)?.removeFromSuperlayer()
        }
        let contentsScale = backingScale * max(1, ceil(camera.scale))
        var icons: [IconCacheKey: CGImage]?
        let now = ContinuousClock.now
        let singleSelectedID = selection.count == 1 ? selection.first : nil

        for id in visible {
            guard let placement = layout.nodes[id], let node = board.nodes[id],
                let tree = trees[placement.rootID], let origin = rootIndex[placement.rootID]
            else { continue }
            let topic = topics[id] ?? reusableTopics.popLast() ?? TopicLayer()
            if topic.layer.superlayer !== tree {
                topic.layer.removeFromSuperlayer()
                tree.addSublayer(topic.layer)
            }
            topics[id] = topic
            var frame = placement.frame.offsetBy(dx: -origin.x, dy: -origin.y)
            if let drag, drag.movedIDs.contains(id), !drag.rootIDs.contains(placement.rootID) {
                frame = frame.offsetBy(dx: drag.offset.width, dy: drag.offset.height)
            }
            topic.layer.frame = frame
            let isSelected = selection.contains(id)
            let isHovered = hoveredNodeID == id && drag == nil
            let isDisclosureHovered = hoveredDisclosureID == id && drag == nil
            let showsExpandedDisclosure =
                isHovered || isDisclosureHovered || singleSelectedID == id
            if drag?.movedIDs.contains(id) == true {
                topic.layer.opacity = CanvasStyle.draggedTopicOpacity
                topic.layer.zPosition = 4
            } else {
                topic.layer.opacity =
                    focusedTopics?.contains(id) == false
                    ? CanvasStyle.unfocusedBranchOpacity
                    : (cutTopics.contains(id) ? CanvasStyle.cutTopicOpacity : 1)
                topic.layer.zPosition = isSelected ? 2 : (isHovered ? 1 : 0)
            }
            let kind = node.content.kind
            let isEditingTitle = editingTitleIDs.contains(id)
            let isActivePaneNode = (kind == .agent || kind == .gitChanges) && id == activePaneNodeID
            if kind.isResource, camera.scale >= CanvasStyle.textDetailScale, icons == nil {
                icons = resourceIcons(contentsScale: contentsScale)
            }
            let iconKey = IconCacheKey(kind: kind, isActivePane: isActivePaneNode)
            let tileColor =
                kind.isResource && camera.scale >= CanvasStyle.textDetailScale
                ? CanvasStyle.resourceIconPalette(for: kind, isActivePane: isActivePaneNode).tile.cgColor : nil
            topic.configure(
                node: node, depth: placement.depth, descendantCount: placement.descendantCount,
                isCollapsed: placement.children.isEmpty && !node.children.isEmpty,
                selected: isSelected, isHovered: isHovered,
                showsExpandedDisclosure: showsExpandedDisclosure, isDisclosureHovered: isDisclosureHovered,
                scale: camera.scale, contentsScale: contentsScale, runtimeDetail: runtimeDetails[id],
                resourceIcon: icons?[iconKey], resourceTileColor: tileColor,
                isEditingTitle: isEditingTitle,
                agentRunState: kind == .agent ? agentRunStates[id] : nil,
                agentSummary: agentSummaries[id], side: placement.side
            )
            topic.configureBackground(
                showsCard: !isEditingTitle || kind.isResource, depth: placement.depth, kind: kind,
                isHovered: isHovered, isActiveAgent: isActivePaneNode,
                editDeadline: agentEditedTopics[id], now: now)
        }

        // Collect ancestor edges of selected topics so the active lineage highlights cleanly.
        var highlightedEdges = Set<EdgePair>()
        if !selection.isEmpty && drag == nil {
            let parents = board.parents
            for selectedID in selection {
                var current = selectedID
                while let parent = parents[current] {
                    if !highlightedEdges.insert(EdgePair(parent: parent, child: current)).inserted { break }
                    current = parent
                }
            }
        }

        // Query edges separately: a connector can cross the viewport while both endpoints are outside it.
        var edgeGroups: [EdgeGroup: [EdgeGeometry]] = [:]
        func branchOffset(_ placement: PlacedNode) -> CGSize {
            guard let drag, drag.movedIDs.contains(placement.id), !drag.rootIDs.contains(placement.rootID) else {
                return .zero
            }
            return drag.offset
        }
        var pending = layout.roots.map(\.id)
        while let id = pending.popLast() {
            guard let parent = layout.nodes[id], let rootOrigin = rootIndex[parent.rootID] else { continue }
            let offset = drag?.rootIDs.contains(parent.rootID) == true ? drag?.offset ?? .zero : .zero
            let rootQuery = query.offsetBy(dx: -offset.width, dy: -offset.height)
            let movedQuery = rootQuery.offsetBy(dx: -(drag?.offset.width ?? 0), dy: -(drag?.offset.height ?? 0))
            guard
                parent.subtreeBounds.intersects(rootQuery)
                    || (drag != nil && parent.subtreeBounds.intersects(movedQuery))
            else { continue }
            guard max(parent.subtreeBounds.width, parent.subtreeBounds.height) >= minimumExtent else { continue }
            for childID in parent.children {
                guard let child = layout.nodes[childID] else { continue }
                pending.append(childID)
                let childOffset = branchOffset(child)
                let parentOffset = branchOffset(parent)
                let start = CGPoint(
                    x: child.side.outerEdge(of: parent.frame) + parentOffset.width,
                    y: parent.frame.midY + parentOffset.height)
                let end = CGPoint(
                    x: child.side.innerEdge(of: child.frame) + childOffset.width,
                    y: child.frame.midY + childOffset.height)
                let box = CGRect(
                    x: min(start.x, end.x), y: min(start.y, end.y) - CanvasStyle.rootEdgeWidth,
                    width: max(abs(end.x - start.x), 1),
                    height: max(abs(end.y - start.y), 1) + CanvasStyle.rootEdgeWidth * 2
                )
                guard box.intersects(rootQuery), drag?.topLevelIDs.contains(childID) != true else { continue }
                let a = CGPoint(x: start.x - rootOrigin.x, y: start.y - rootOrigin.y)
                let b = CGPoint(x: end.x - rootOrigin.x, y: end.y - rootOrigin.y)
                let dimmed = focusedTopics.map { !$0.contains(id) || !$0.contains(childID) } ?? false
                let tier: EdgeTier
                if !dimmed && highlightedEdges.contains(EdgePair(parent: id, child: childID)) {
                    tier = .highlighted
                } else if parent.depth == 0 {
                    tier = .root
                } else {
                    tier = .standard
                }
                let group = EdgeGroup(rootID: parent.rootID, dimmed: dimmed, tier: tier)
                edgeGroups[group, default: []].append(EdgeGeometry(start: a, end: b))
            }
        }
        var activeBatches = Set<BatchKey>()
        let standardColor = CanvasStyle.edgeColor.cgColor
        let rootColor = CanvasStyle.rootEdgeColor.cgColor
        let highlightedColor = CanvasStyle.highlightedEdgeColor.cgColor
        for (group, segments) in edgeGroups {
            guard let tree = trees[group.rootID] else { continue }
            let color: CGColor
            let baseWidth: CGFloat
            let zPosition: CGFloat
            switch group.tier {
            case .highlighted:
                color = highlightedColor
                baseWidth = CanvasStyle.highlightedEdgeWidth
                zPosition = -0.5
            case .root:
                color = rootColor
                baseWidth = CanvasStyle.rootEdgeWidth
                zPosition = -1
            case .standard:
                color = standardColor
                baseWidth = CanvasStyle.edgeWidth
                zPosition = -1
            }
            for start in stride(from: 0, to: segments.count, by: edgesPerBatch) {
                let key = BatchKey(group: group, index: start / edgesPerBatch)
                activeBatches.insert(key)
                let batch = connectorBatches[key] ?? ConnectorBatch()
                connectorBatches[key] = batch
                if batch.layer.superlayer !== tree {
                    batch.layer.removeFromSuperlayer()
                    tree.insertSublayer(batch.layer, at: 0)
                }
                batch.layer.zPosition = zPosition
                batch.update(
                    segments[start..<min(start + edgesPerBatch, segments.count)],
                    color: color, width: baseWidth / camera.scale)
                batch.layer.opacity = group.dimmed ? CanvasStyle.unfocusedBranchOpacity : 1
            }
        }
        for key in Set(connectorBatches.keys).subtracting(activeBatches) {
            connectorBatches.removeValue(forKey: key)?.layer.removeFromSuperlayer()
        }
    }

    func showMarquee(_ rect: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marquee.path = rect.map { CGPath(rect: $0, transform: nil) }
        CATransaction.commit()
    }

    func showConnectionPreview(_ route: RelationshipRoute?, scale: CGFloat, backing: CGFloat) {
        relationships.showPreview(route, in: world, scale: scale, backing: backing)
    }

    func showRelationshipHandle(at point: CGPoint?) {
        guard let point else {
            if relationshipHandle.path != nil { relationshipHandle.path = nil }
            return
        }
        let radius = CanvasStyle.relationshipHandleDiameter / 2
        let frame = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        relationshipHandle.path = CGPath(ellipseIn: frame, transform: nil)
        relationshipHandle.fillColor = CanvasStyle.canvasBackgroundColor.cgColor
        relationshipHandle.strokeColor = NSColor.controlAccentColor.cgColor
        relationshipHandle.lineWidth = CanvasStyle.selectedBorderWidth
    }

    func showDropTarget(_ indicator: MapDropIndicator?, connecting: Bool = false) {
        guard indicator != nil || dropIndicator.path != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let accent = NSColor.controlAccentColor
        dropIndicator.strokeColor = accent.cgColor
        dropIndicator.lineWidth = connecting ? CanvasStyle.selectedBorderWidth : CanvasStyle.dropOutlineWidth
        switch indicator {
        case .child(let rect, let radius):
            let padding = connecting ? 0 : CanvasStyle.dropOutlinePadding
            dropIndicator.fillColor = connecting ? nil : accent.withAlphaComponent(CanvasStyle.selectionOpacity).cgColor
            dropIndicator.path = CGPath(
                roundedRect: rect.insetBy(dx: -padding, dy: -padding),
                cornerWidth: radius + padding, cornerHeight: radius + padding,
                transform: nil)
        case .sibling(let line):
            let path = CGMutablePath()
            path.move(to: line.origin)
            path.addLine(to: CGPoint(x: line.maxX, y: line.minY))
            dropIndicator.fillColor = nil
            dropIndicator.path = path
        case nil:
            dropIndicator.path = nil
        }
    }
}

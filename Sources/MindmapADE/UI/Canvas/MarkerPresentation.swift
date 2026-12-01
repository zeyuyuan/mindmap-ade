import AppKit
import CoreText
import MindMapCore

nonisolated enum MarkerCategory: CaseIterable, Hashable {
    case tag, priority, icon
    var title: String {
        switch self {
        case .tag: "Tags"
        case .priority: "Priority"
        case .icon: "Icons"
        }
    }
}

extension NodePriority {
    nonisolated var title: String {
        switch self {
        case .p0: "Urgent"
        case .p1: "High"
        case .p2: "Medium"
        case .p3: "Low"
        }
    }
}

extension NodeMarker {
    nonisolated var category: MarkerCategory {
        switch self {
        case .priority: .priority
        case .icon: .icon
        case .tag: .tag
        }
    }

    nonisolated var label: String {
        switch self {
        case .priority(let priority): "\(priority.rawValue) · \(priority.title)"
        case .tag(let tag): tag.name
        case .icon(let icon): icon.rawValue.capitalized
        }
    }

    var symbol: (String, NSColor) {
        switch self {
        case .priority: return ("circle.fill", .labelColor)
        case .tag(.standard(let t)):
            return switch t {
            case .verify: ("clock", .systemBlue)
            case .blocked: ("nosign", .systemRed)
            case .performance: ("gauge.with.needle", .systemTeal)
            case .bug: ("ladybug", .systemIndigo)
            case .discussion: ("bubble.left.and.bubble.right", .systemBlue)
            case .accessibility: ("accessibility", .systemIndigo)
            case .regression: ("arrow.uturn.backward", .systemBrown)
            }
        case .tag(.custom(let id, _)):
            let shapes = [
                "tag", "seal", "diamond", "hexagon", "square.on.circle", "bookmark",
            ]
            let colors: [NSColor] = [
                .systemIndigo, .systemTeal, .systemPink, .systemGreen, .systemBrown, .systemPurple,
            ]
            return (shapes[Int(id.uuid.0) % shapes.count], colors[Int(id.uuid.1) % colors.count])
        case .icon(let i):
            return switch i {
            case .idea: ("lightbulb", .systemOrange)
            case .lightning: ("bolt", .systemIndigo)
            case .bookmark: ("bookmark", .systemBlue)
            case .star: ("star", .systemYellow)
            case .milestone: ("flag", .systemGreen)
            case .tools: ("wrench.and.screwdriver", .systemIndigo)
            case .question: ("questionmark.circle", .systemPurple)
            case .pin: ("pin", .systemRed)
            }
        }
    }
}

nonisolated enum MarkerGeometry {
    static let disc: CGFloat = 16
    static let gap: CGFloat = 4
    static let fontSize: CGFloat = 11
    static let tagGlyph: CGFloat = 10
    static let shortcutSize: CGFloat = 24
    static let selectionMark = CGSize(width: 12, height: 2)
    static let panelGap: CGFloat = 8
    static let panelRadius: CGFloat = 12
    static let panelSurfaceOpacity = 0.80
    static let pickerGlyph: CGFloat = 20
    static let pickerInset: CGFloat = 12
    static let pickerRowHeight: CGFloat = 28
    static let iconCellHeight: CGFloat = 36
    static let choiceRadius: CGFloat = 8

    static func selectionSegments(in rect: CGRect, mixed: Bool) -> [CGRect] {
        guard mixed else { return [rect] }
        let width = (rect.width - gap) / 2
        return [
            CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height),
            CGRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height),
        ]
    }
    // NSCache is thread-safe. Core Text measurement is shared by layout and hit testing.
    nonisolated(unsafe) private static let widths: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 1024
        return cache
    }()
    static func tagLabel(_ name: String) -> NSAttributedString {
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)!
        return NSAttributedString(
            string: name,
            attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorFromContextAttributeName as String): true,
            ])
    }

    private static func tagWidth(_ tag: NodeTag) -> CGFloat {
        let key = tag.name as NSString
        if let hit = widths.object(forKey: key) { return CGFloat(hit.doubleValue) }
        let line = CTLineCreateWithAttributedString(tagLabel(tag.name))
        let width = ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + tagGlyph + 3 * gap
        widths.setObject(NSNumber(value: width), forKey: key)
        return width
    }

    static func labelHeight(_ framesetter: CTFramesetter, width: CGFloat) -> CGFloat {
        ceil(
            CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, CFRange(location: 0, length: 0), nil,
                CGSize(width: max(1, width), height: .greatestFiniteMagnitude), nil
            ).height)
    }

    static func leadingInset(_ markers: NodeMarkers, kind: NodeKind) -> CGFloat {
        guard kind.supportsMarkers else { return 0 }
        let count = kind.isResource ? (markers.priority == nil ? 0 : 1) : markers.leadingCount
        return CGFloat(count) * (disc + gap)
    }

    /// Measures the footer and optionally places its chips, in order, relative to the top of the footer.
    static func layoutTags(_ tags: [NodeTag], cardWidth: CGFloat, place: (NodeTag, CGRect) -> Void = { _, _ in })
        -> CGFloat
    {
        guard !tags.isEmpty else { return 0 }
        let pad = min(MapMetrics.horizontalPadding, max(0, (cardWidth - 1) / 2))
        let available = max(1, cardWidth - 2 * pad)
        var x = pad
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for tag in tags {
            let natural = tagWidth(tag)
            let width = min(available, natural)
            if x > pad && x + width > cardWidth - pad {
                x = pad
                y += rowHeight + gap
                rowHeight = 0
            }
            var height = disc
            if natural > available {
                let setter = CTFramesetterCreateWithAttributedString(tagLabel(tag.name))
                height = max(disc, labelHeight(setter, width: width - tagGlyph - 3 * gap) + gap)
            }
            place(tag, CGRect(x: x, y: y, width: width, height: height))
            x += width + gap
            rowHeight = max(rowHeight, height)
        }
        return y + rowHeight + MapMetrics.verticalPadding
    }

    static func size(_ base: CGSize, markers: NodeMarkers, kind: NodeKind) -> CGSize {
        guard kind.supportsMarkers, !markers.isEmpty else { return base }
        var width = base.width + leadingInset(markers, kind: kind)
        if let widest = markers.tags.lazy.map(tagWidth).max() {
            width = max(width, min(widest, MapMetrics.maximumTextWidth) + 2 * MapMetrics.horizontalPadding)
        }
        let footer = layoutTags(markers.tags, cardWidth: width)
        return CGSize(width: width, height: base.height + footer)
    }

    struct Piece {
        let marker: NodeMarker
        var rect: CGRect
    }

    struct Layout {
        let contentHeight: CGFloat
        let pieces: [Piece]

        init(_ markers: NodeMarkers, size: CGSize, kind: NodeKind) {
            guard kind.supportsMarkers, !markers.isEmpty else {
                contentHeight = size.height
                pieces = []
                return
            }
            var pieces: [Piece] = []
            pieces.reserveCapacity(markers.tags.count + markers.leadingCount)
            func appendLeading(_ marker: NodeMarker) {
                let index = pieces.count
                let rect = CGRect(
                    x: MapMetrics.horizontalPadding + CGFloat(index) * (disc + gap), y: -disc / 2,
                    width: disc, height: disc)
                pieces.append(Piece(marker: marker, rect: rect))
            }
            if let priority = markers.priority { appendLeading(.priority(priority)) }
            if !kind.isResource {
                for icon in markers.icons { appendLeading(.icon(icon)) }
            }
            let leadingCount = pieces.count
            let footer = layoutTags(markers.tags, cardWidth: size.width) { tag, rect in
                pieces.append(Piece(marker: .tag(tag), rect: rect))
            }
            contentHeight = max(0, size.height - footer)
            for i in pieces.indices {
                pieces[i].rect.origin.y += i < leadingCount ? contentHeight / 2 : contentHeight
            }
            self.pieces = pieces
        }
    }
}

enum MarkerArtwork {
    enum Style { case symbol, chip }

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 768
        return cache
    }()

    static func drawSelection(in rect: CGRect, mixed: Bool) {
        NSColor.controlAccentColor.setFill()
        for segment in MarkerGeometry.selectionSegments(in: rect, mixed: mixed) {
            NSBezierPath(roundedRect: segment, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        }
    }

    private static func paletteAppearance(_ appearance: NSAppearance) -> NSAppearance.Name {
        appearance.bestMatch(from: [
            .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua,
        ]) ?? .aqua
    }

    static func drawShortcut(_ marker: NodeMarker?, in glyph: CGRect) {
        if let marker {
            draw(marker, in: glyph, style: .symbol, appearance: paletteAppearance(.currentDrawing()))
        } else {
            NSColor.secondaryLabelColor.setFill()
            for offset: CGFloat in [-5, 0, 5] {
                NSBezierPath(ovalIn: CGRect(x: glyph.midX + offset - 1.4, y: glyph.midY - 1.4, width: 2.8, height: 2.8))
                    .fill()
            }
        }
    }

    static func image(_ marker: NodeMarker, size: CGSize, style: Style = .symbol) -> NSImage {
        let appearance = NSAppearance.currentDrawing()
        let ap = paletteAppearance(appearance)
        let key = "\(marker)-\(size.width)-\(size.height)-\(style)-\(ap.rawValue)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let image = NSImage(size: size, flipped: false) { rect in
            MainActor.assumeIsolated {
                appearance.performAsCurrentDrawingAppearance {
                    draw(marker, in: rect, style: style, appearance: ap)
                }
            }
            return true
        }
        image.isTemplate = false
        cache.setObject(image, forKey: key)
        return image
    }

    private static func draw(_ marker: NodeMarker, in rect: CGRect, style: Style, appearance: NSAppearance.Name) {
        let dark = appearance == .darkAqua || appearance == .accessibilityHighContrastDarkAqua
        let contrast = appearance == .accessibilityHighContrastDarkAqua || appearance == .accessibilityHighContrastAqua
        switch marker {
        case .priority(let p):
            let colors = CanvasStyle.priorityColors(p, dark: dark, contrast: contrast)
            let circle = rect
            colors.0.setFill()
            NSBezierPath(ovalIn: circle).fill()
            drawCenteredLabel(
                p.rawValue, in: circle, color: colors.1,
                font: .monospacedDigitSystemFont(
                    ofSize: max(9, floor(circle.height / 2)), weight: .semibold))
        case .tag, .icon:
            let (symbol, color) = marker.symbol
            let fraction: CGFloat = contrast ? 0.55 : (dark ? 0.22 : 0.30)
            let tint = color.blended(withFraction: fraction, of: .labelColor) ?? color
            func drawGlyph(in frame: CGRect) {
                if marker == .tag(.standard(.bug)) {
                    drawBug(in: frame, color: tint, contrast: contrast)
                } else {
                    drawSymbol(symbol, tint: tint, in: frame)
                }
            }
            switch style {
            case .symbol:
                drawGlyph(in: rect)
            case .chip:
                let radius = MarkerGeometry.disc / 2
                let capsule = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
                NSColor.labelColor.withAlphaComponent(dark ? 0.10 : 0.055).setFill()
                capsule.fill()
                if contrast {
                    NSColor.secondaryLabelColor.setStroke()
                    capsule.stroke()
                }
                let gap = MarkerGeometry.gap
                let side = MarkerGeometry.tagGlyph
                drawGlyph(in: CGRect(x: rect.minX + gap, y: rect.midY - side / 2, width: side, height: side))
                let width = rect.width - 3 * gap - side
                guard width > 0, let context = NSGraphicsContext.current?.cgContext else { return }
                let setter = CTFramesetterCreateWithAttributedString(MarkerGeometry.tagLabel(marker.label))
                let height = MarkerGeometry.labelHeight(setter, width: width)
                let label = CGRect(
                    x: rect.minX + 2 * gap + side, y: rect.midY - height / 2, width: width, height: height)
                let frame = CTFramesetterCreateFrame(
                    setter, CFRange(location: 0, length: 0), CGPath(rect: label, transform: nil), nil)
                context.saveGState()
                context.textMatrix = .identity
                context.setFillColor(NSColor.labelColor.cgColor)
                CTFrameDraw(frame, context)
                context.restoreGState()
            }
        }
    }

    /// An open beetle silhouette that retains its antennae and wing seam at canvas size.
    private static func drawBug(in rect: CGRect, color: NSColor, contrast: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let path = NSBezierPath(
            roundedRect: CGRect(x: 5.8, y: 3.1, width: 8.4, height: 10.2), xRadius: 4.2, yRadius: 4.2)
        path.lineWidth = contrast ? 1.9 : 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        func stroke(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
            path.move(to: CGPoint(x: x, y: y))
            path.line(to: CGPoint(x: endX, y: endY))
        }
        path.move(to: CGPoint(x: 7.2, y: 12.5))
        path.curve(
            to: CGPoint(x: 12.8, y: 12.5), controlPoint1: CGPoint(x: 6.9, y: 17.0),
            controlPoint2: CGPoint(x: 13.1, y: 17.0))
        stroke(8.2, 15.2, 6.8, 17.3)
        stroke(11.8, 15.2, 13.2, 17.3)
        stroke(10, 11, 10, 6.2)
        for (y, endY): (CGFloat, CGFloat) in [(5.8, 3.7), (8.2, 8.2), (10.6, 12.7)] {
            stroke(5.9, y, 2.7, endY)
            stroke(14.1, y, 17.3, endY)
        }
        let ink = path.bounds.insetBy(dx: -path.lineWidth / 2, dy: -path.lineWidth / 2)
        let fit = min(rect.width / ink.width, rect.height / ink.height)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: fit, y: fit)
        context.translateBy(x: -ink.midX, y: -ink.midY)
        color.setStroke()
        path.stroke()
    }

    private struct SymbolKey: Hashable {
        let name: String
        let pointSize: CGFloat
    }
    private static var symbols: [SymbolKey: (image: NSImage, ink: CGRect)] = [:]

    /// SF Symbols include different transparent margins. Measure each configuration once,
    /// then draw its original vector at the destination's backing scale.
    private static func inkBounds(of image: NSImage) -> CGRect {
        let source = CGRect(origin: .zero, size: image.size)
        let scale: CGFloat = 4
        let w = Int(ceil(source.width * scale))
        let h = Int(ceil(source.height * scale))
        guard
            let bitmap = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self)
        else { return source }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.clear(source)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        image.draw(in: source)
        NSGraphicsContext.restoreGraphicsState()
        var left = w
        var right = -1
        var top = h
        var bottom = -1
        for y in 0..<h {
            for x in 0..<w where bytes[(y * w + x) * 4 + 3] > 16 {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        guard right >= left, bottom >= top else { return source }
        return CGRect(
            x: CGFloat(left) / scale, y: CGFloat(h - bottom - 1) / scale,
            width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale)
    }

    private static func drawSymbol(_ name: String, tint: NSColor, in rect: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let key = SymbolKey(name: name, pointSize: rect.height)
        let glyph: (image: NSImage, ink: CGRect)
        if let cached = symbols[key] {
            glyph = cached
        } else {
            let config = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .medium).applying(
                .preferringMonochrome())
            guard
                let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
                    config)
            else { return }
            glyph = (image, inkBounds(of: image))
            symbols[key] = glyph
        }
        let fit = min(rect.width / glyph.ink.width, rect.height / glyph.ink.height)
        let bounds = CGRect(
            x: rect.midX - glyph.ink.midX * fit, y: rect.midY - glyph.ink.midY * fit,
            width: glyph.image.size.width * fit, height: glyph.image.size.height * fit)
        context.saveGState()
        context.clip(to: rect)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.image.draw(in: bounds)
        context.setBlendMode(.sourceIn)
        context.setFillColor(tint.cgColor)
        context.fill(bounds)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func drawCenteredLabel(_ value: String, in rect: CGRect, color: NSColor, font: NSFont) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(
            string: value, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let h = ceil(text.size().height)
        text.draw(in: CGRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h))
    }
}

/// Only visible marked cards acquire decoration layers; camera pans reuse their contents.
final class MarkerDecoration {
    private struct State: Equatable {
        let markers: NodeMarkers
        let size: CGSize
        let kind: NodeKind
        let scale: CGFloat
        let appearance: NSAppearance.Name
    }
    private var layers: [CALayer] = []
    private var previous: State?
    private var contentHeight: CGFloat = 0

    @discardableResult
    func update(
        in parent: CALayer, markers: NodeMarkers, size: CGSize, kind: NodeKind,
        scale: CGFloat
    ) -> CGFloat {
        let state = State(
            markers: markers, size: size, kind: kind, scale: scale,
            appearance: NSAppearance.currentDrawing().name)
        if state == previous { return contentHeight }
        previous = state
        let layout = MarkerGeometry.Layout(markers, size: size, kind: kind)
        contentHeight = layout.contentHeight
        let pieces = layout.pieces
        while layers.count > pieces.count { layers.removeLast().removeFromSuperlayer() }
        for (i, piece) in pieces.enumerated() {
            if i == layers.count {
                let l = CALayer()
                parent.addSublayer(l)
                layers.append(l)
            }
            let layer = layers[i]
            layer.frame = piece.rect
            let style: MarkerArtwork.Style = if case .tag = piece.marker { .chip } else { .symbol }
            let image = MarkerArtwork.image(piece.marker, size: piece.rect.size, style: style)
            layer.contentsScale = scale
            layer.contents = image.layerContents(forContentsScale: scale)
        }
        return layout.contentHeight
    }
}

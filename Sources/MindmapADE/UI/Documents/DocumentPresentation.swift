import AppKit
import BlockDocuments

/// Shared typography and semantic attributes for TextKit editing and Core Text previews.
enum DocumentPresentation {
    typealias Block = BlockDocument.Block
    typealias Run = BlockDocument.Run
    static let bodySize: CGFloat = 13
    static let headingSizes: [CGFloat] = [20, 16, 14]
    static let gutter: CGFloat = 20
    static let paragraphSpacing: CGFloat = 4
    static let verticalInset: CGFloat = 8
    static let listIndent: CGFloat = 16
    static let dragThreshold: CGFloat = 4
    static let dropLineWidth: CGFloat = 2
    static let handlePointSize: CGFloat = 10
    static let handleOpacity: CGFloat = 0.55
    static let previewCharacterLimit = 1024
    static let kindKey = NSAttributedString.Key("BlockDocument.kind")
    static let marksKey = NSAttributedString.Key("BlockDocument.marks")
    static let markerKey = NSAttributedString.Key("BlockDocument.marker")
    static let languageKey = NSAttributedString.Key("BlockDocument.language")
    private struct Style: Hashable {
        let kind: Block.Kind
        let marks: BlockDocument.Marks
    }
    private static var styles: [Style: [NSAttributedString.Key: Any]] = [:]

    static func marker(_ kind: Block.Kind) -> String {
        switch kind {
        case .paragraph: ""
        case .bullet: "• "
        case .task: "☐ "
        case .completedTask: "☑︎ "
        case .quote: "│ "
        // An empty formatted block still needs an attributed insertion point.
        case .heading1, .heading2, .heading3, .code: "\u{200B}"
        }
    }

    static func attributes(
        _ kind: Block.Kind, marks: BlockDocument.Marks = [], link: String? = nil, language: String? = nil
    ) -> [NSAttributedString.Key: Any] {
        let style = Style(kind: kind, marks: marks.intersection([.bold, .italic, .code]))
        var result: [NSAttributedString.Key: Any]
        if let cached = styles[style] {
            result = cached
        } else {
            result = baseAttributes(style)
            styles[style] = result
        }
        if let language, kind == .code { result[languageKey] = language }
        if let link {
            result[.link] = link
            result[.foregroundColor] = NSColor.linkColor
            result[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return result
    }

    private static func baseAttributes(_ style: Style) -> [NSAttributedString.Key: Any] {
        let kind = style.kind
        let marks = style.marks
        let size: CGFloat
        switch kind {
        case .heading1: size = headingSizes[0]
        case .heading2: size = headingSizes[1]
        case .heading3: size = headingSizes[2]
        default: size = bodySize
        }
        let weight: NSFont.Weight = marks.contains(.bold) ? .bold : (size > bodySize ? .semibold : .regular)
        var font =
            kind == .code || marks.contains(.code)
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        if marks.contains(.italic) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = paragraphSpacing
        if [.bullet, .task, .completedTask, .quote].contains(kind) { paragraph.headIndent = listIndent }
        var result: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: kind == .completedTask || kind == .quote ? NSColor.secondaryLabelColor : .labelColor,
            .paragraphStyle: paragraph, kindKey: kind.rawValue, marksKey: marks.rawValue,
        ]
        if kind == .completedTask { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return result
    }

    static func attributed(_ document: BlockDocument, previewLimit: Int? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, block) in document.blocks.enumerated() {
            if let previewLimit, result.length >= previewLimit { break }
            if index > 0 { result.append(NSAttributedString(string: "\n", attributes: attributes(.paragraph))) }
            result.append(attributed(block, limit: previewLimit.map { $0 - result.length }))
        }
        return result
    }

    static func attributed(_ block: Block, limit: Int? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let prefix = marker(block.kind)
        if !prefix.isEmpty {
            var style = attributes(block.kind, language: block.language)
            style[markerKey] = true
            style.removeValue(forKey: .strikethroughStyle)
            result.append(NSAttributedString(string: prefix, attributes: style))
        }
        for run in block.runs {
            if let limit, result.length >= limit { break }
            let text = limit.map { String(run.text.prefix(max(0, $0 - result.length))) } ?? run.text
            result.append(
                NSAttributedString(
                    string: text.replacingOccurrences(of: "\n", with: "\u{2028}"),
                    attributes: attributes(block.kind, marks: run.marks, link: run.link, language: block.language)))
        }
        return result
    }

    struct Paragraph {
        let range: NSRange
        let body: NSRange
        let kind: Block.Kind
        let language: String?
    }

    static func paragraph(at location: Int, in value: NSAttributedString) -> Paragraph {
        let string = value.mutableStringView
        var start = 0
        var end = 0
        string.getParagraphStart(
            &start, end: nil, contentsEnd: &end, for: NSRange(location: min(location, value.length), length: 0))
        let range = NSRange(location: start, length: end - start)
        let style = range.length > 0 ? value.attributes(at: start, effectiveRange: nil) : [:]
        let kind = (style[kindKey] as? String).flatMap(Block.Kind.init(rawValue:)) ?? .paragraph
        let markerLength = marker(kind).utf16.count
        let hasMarker =
            style[markerKey] != nil && range.length >= markerLength
            && string.substring(with: NSRange(location: start, length: markerLength)) == marker(kind)
        let offset = hasMarker ? markerLength : 0
        // Native insertion services can inherit attributes from the preceding newline.
        // Only a leading marker establishes a non-paragraph block.
        return Paragraph(
            range: range, body: NSRange(location: start + offset, length: range.length - offset),
            kind: hasMarker ? kind : .paragraph, language: hasMarker ? style[languageKey] as? String : nil)
    }

    static func block(_ paragraph: Paragraph, in value: NSAttributedString, clippedTo clip: NSRange? = nil) -> Block {
        var block = Block(paragraph.kind, language: paragraph.language)
        let body = clip.map { NSIntersectionRange(paragraph.body, $0) } ?? paragraph.body
        let string = value.mutableStringView
        value.enumerateAttributes(in: body) { attrs, range, _ in
            let marks = BlockDocument.Marks(rawValue: attrs[marksKey] as? Int ?? 0)
            let link = attrs[.link] as? String ?? (attrs[.link] as? URL)?.absoluteString
            let text = string.substring(with: range).replacingOccurrences(of: "\u{2028}", with: "\n")
            block.append(Run(text, marks: marks, link: link))
        }
        return block
    }

    static func document(in value: NSAttributedString, range: NSRange? = nil) -> BlockDocument {
        let range = range ?? NSRange(location: 0, length: value.length)
        var blocks: [Block] = []
        var start = range.location
        while start <= NSMaxRange(range) {
            let p = paragraph(at: start, in: value)
            var part = block(p, in: value, clippedTo: range)
            if range.location > p.body.location || NSMaxRange(range) < NSMaxRange(p.body) {
                part.kind = .paragraph
                part.language = nil
            }
            blocks.append(part)
            start = NSMaxRange(p.range) + 1
        }
        return BlockDocument(blocks: blocks)
    }
}

extension NSAttributedString {
    /// NSTextStorage's backing NSString supports local range queries without copying the document into a Swift String.
    fileprivate var mutableStringView: NSString {
        if let storage = self as? NSMutableAttributedString { return storage.mutableString }
        return string as NSString
    }
}

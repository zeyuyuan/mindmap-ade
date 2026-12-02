import Foundation

extension MindMapBoard {
    /// Parse external text as a forest only when it contains an explicit outline.
    public func pastingTextOutline(
        _ text: String, under parent: UUID?, positionRoots: ((MindMapBoard) -> [UUID: CGPoint])? = nil
    ) throws -> (edit: BoardEdit, ids: [UUID])? {
        guard let entries = TopicOutline.parse(text) else { return nil }
        guard entries.count <= Self.maximumNodeCount - nodes.count else { throw BranchPasteError.topicLimit }
        var topics = entries.map { MapNode(text: $0.title) }
        var incoming: [RootPlacement] = []
        for (index, entry) in entries.enumerated() {
            let id = topics[index].id
            if let owner = entry.parent {
                topics[owner].children.append(id)
            } else {
                incoming.append(RootPlacement(id: id))
            }
        }
        var edit = BoardEdit(nodes: topics.map { NodeReplacement(id: $0.id, node: $0) })
        if parent == nil, let positionRoots {
            var forest = MindMapBoard(root: topics[0])
            forest.apply(BoardEdit(nodes: edit.nodes, roots: incoming))
            let positions = positionRoots(forest)
            for index in incoming.indices {
                if let position = positions[incoming[index].id] { incoming[index].position = position }
            }
        }
        try attachPastedRoots(incoming, under: parent, to: &edit)
        return (edit, incoming.map(\.id))
    }
}

private enum TopicOutline {
    struct Entry {
        var title: String
        let parent: Int?
    }

    private enum Kind: Equatable {
        case plain, item, fence
        case heading(Int)
    }

    private struct Line {
        let indent: Int
        let kind: Kind
        let title: Substring

        init?(_ raw: Substring) {
            var column = 0
            var body = raw.drop { character in
                switch character {
                case " ": column += 1
                case "\t": column += 4 - column % 4
                default: return false
                }
                return true
            }
            while body.last?.isWhitespace == true { body.removeLast() }
            guard let first = body.first else { return nil }
            indent = column
            var marker = body.prefix(0)
            var style = Kind.plain
            switch first {
            case "#":
                marker = body.prefix { $0 == "#" }
                if marker.count <= 6 { style = .heading(marker.count) }
            case "-", "+", "*", "•", "◦", "▪", "‣":
                marker = body.prefix(1)
                style = .item
            case "0"..."9":
                let digits = body.prefix { $0.isASCII && $0.isNumber }
                if digits.count <= 9, let delimiter = body[digits.endIndex...].first,
                    delimiter == "." || delimiter == ")"
                {
                    marker = body[..<body.index(after: digits.endIndex)]
                    style = .item
                }
            default: break
            }
            if body.hasPrefix("```") || body.hasPrefix("~~~") {
                kind = .fence
                title = body
            } else if style != .plain, body[marker.endIndex...].first?.isWhitespace == true {
                kind = style
                title = body[marker.endIndex...].drop(while: \.isWhitespace)
            } else {
                kind = .plain
                title = body
            }
        }
    }

    static func parse(_ text: String) -> [Entry]? {
        guard text.contains(where: \.isNewline) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).compactMap(Line.init)
        guard lines.count > 1, !lines.contains(where: { $0.kind == .fence }) else { return nil }
        if lines.allSatisfy({ $0.kind == .plain }) { return indented(lines) }
        if let entries = markdown(lines) { return entries }
        // Some text editors add bullets just to the leaves of an otherwise indented outline.
        guard lines.allSatisfy({ $0.kind == .plain || $0.kind == .item }),
            lines.contains(where: { $0.kind == .plain && $0.indent > lines[0].indent })
        else { return nil }
        return indented(lines)
    }

    private static func indented(_ lines: [Line]) -> [Entry]? {
        let baseline = lines[0].indent
        guard lines.contains(where: { $0.indent > baseline }) else { return nil }
        var ancestors: [(indent: Int, index: Int)] = []
        var entries: [Entry] = []
        for line in lines {
            if let previous = ancestors.last, line.indent < previous.indent {
                while let last = ancestors.last, last.indent > line.indent { ancestors.removeLast() }
                // A dedent should return to a previously established level.
                guard ancestors.last?.indent == line.indent else { return nil }
            }
            if ancestors.last?.indent == line.indent { ancestors.removeLast() }
            entries.append(Entry(title: String(line.title), parent: ancestors.last?.index))
            ancestors.append((line.indent, entries.count - 1))
        }
        return entries
    }

    private static func markdown(_ lines: [Line]) -> [Entry]? {
        var headings: [(rank: Int, index: Int)] = []
        var items: [(indent: Int, index: Int)] = []
        var entries: [Entry] = []
        for line in lines {
            switch line.kind {
            case .heading(let rank):
                items.removeAll(keepingCapacity: true)
                while let last = headings.last, last.rank >= rank { headings.removeLast() }
                entries.append(Entry(title: String(line.title), parent: headings.last?.index))
                headings.append((rank, entries.count - 1))
            case .item:
                while let last = items.last, last.indent >= line.indent { items.removeLast() }
                entries.append(Entry(title: String(line.title), parent: items.last?.index ?? headings.last?.index))
                items.append((line.indent, entries.count - 1))
            case .plain where entries.isEmpty:
                // A title followed by a list is a common outline copied from a document.
                entries.append(Entry(title: String(line.title), parent: nil))
                headings.append((0, 0))
            case .plain:
                let owner: Int
                if let item = items.last, line.indent > item.indent {
                    owner = item.index
                } else if items.isEmpty, let heading = headings.last, heading.rank > 0 {
                    owner = heading.index
                } else {
                    return nil
                }
                entries[owner].title.append("\n")
                entries[owner].title.append(contentsOf: line.title)
            case .fence: return nil
            }
        }
        return entries.count > 1 ? entries : nil
    }
}

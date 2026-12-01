import Foundation
import MindMapCore

nonisolated enum MapSearch {
    struct Traversal: Sendable {
        private enum Level: Sendable {
            case roots(Int)
            case children(UUID, Int)
            case start(UUID)
        }

        // Keep only the next child index per ancestor. No copies of the board or its unvisited nodes.
        private var levels: [Level]
        fileprivate var buffered: Match?

        init(root: UUID?) {
            levels = root.map { [.start($0)] } ?? [.roots(0)]
        }

        mutating func next(in board: MindMapBoard) -> MapNode? {
            while let level = levels.popLast() {
                let id: UUID
                switch level {
                case .roots(let index):
                    guard board.roots.indices.contains(index) else { continue }
                    id = board.roots[index].id
                    if index + 1 < board.roots.count { levels.append(.roots(index + 1)) }
                case .children(let parent, let index):
                    guard let children = board.nodes[parent]?.children, children.indices.contains(index)
                    else { continue }
                    id = children[index]
                    if index + 1 < children.count { levels.append(.children(parent, index + 1)) }
                case .start(let root):
                    id = root
                }
                guard let node = board.nodes[id] else { continue }
                if !node.children.isEmpty { levels.append(.children(id, 0)) }
                return node
            }
            return nil
        }
    }

    struct Match: Identifiable, Sendable {
        let id: UUID
        let snippet: String
    }

    @concurrent static func page(
        for query: String, in board: MindMapBoard, from start: Traversal, pageSize: Int = 8
    ) async throws -> (matches: [Match], next: Traversal?) {
        var traversal = start
        let term = Query(query)
        var matches: [Match] = []
        if let first = traversal.buffered {
            matches.append(first)
            traversal.buffered = nil
        }
        while let node = traversal.next(in: board) {
            try Task.checkCancellation()
            guard let (source, range) = term.match(in: node) else { continue }
            let scalars = source.unicodeScalars
            let start =
                scalars.index(range.lowerBound, offsetBy: -64, limitedBy: scalars.startIndex)
                ?? scalars.startIndex
            let excerpt = scalars[start...].prefix(192)
            let leading = start == scalars.startIndex ? "" : "…"
            let trailing = excerpt.endIndex == scalars.endIndex ? "" : "…"
            let match = Match(id: node.id, snippet: leading + String(excerpt) + trailing)
            if matches.count == pageSize {
                traversal.buffered = match
                return (matches, traversal)
            }
            matches.append(match)
        }
        return (matches, nil)
    }

    private struct Query {
        enum Field: String { case tag, priority, icon }
        let field: Field?
        let text: String

        init(_ query: String) {
            if let colon = query.firstIndex(of: ":"), let field = Field(rawValue: query[..<colon].lowercased()) {
                self.field = field
                text = query[query.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            } else {
                field = nil
                text = query
            }
        }

        private func find(in value: String) -> (String, Range<String.Index>)? {
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            if field != nil {
                guard value.compare(text, options: options) == .orderedSame else { return nil }
                return (value, value.startIndex..<value.endIndex)
            }
            return value.range(of: text, options: options).map { (value, $0) }
        }

        func match(in node: MapNode) -> (String, Range<String.Index>)? {
            guard !text.isEmpty else { return nil }
            if field == nil {
                let title = node.title
                if let result = find(in: title) { return result }
                if node.content.kind.isResource {
                    let body = node.mapToolText
                    if body != title, let result = find(in: body) { return result }
                    if case .agent(let agent) = node.content, let progress = agent.progress,
                        let result = find(in: progress)
                    {
                        return result
                    }
                }
            }
            guard node.content.kind.supportsMarkers, !node.markers.isEmpty else { return nil }
            if field == nil || field == .priority, let priority = node.markers.priority,
                let result = find(in: priority.rawValue)
            {
                return result
            }
            if field == nil || field == .icon {
                for icon in node.markers.icons {
                    if let result = find(in: icon.rawValue) { return result }
                }
            }
            if field == nil || field == .tag {
                for tag in node.markers.tags {
                    if tag.aliases.contains(where: { find(in: $0) != nil }) {
                        let title = tag.name
                        return (title, title.startIndex..<title.endIndex)
                    }
                }
            }
            return nil
        }
    }
}

extension MapNode {
    nonisolated var mapToolText: String {
        switch content {
        case .text: text
        case .note: editableDocument.markdown
        case .project(let project): project.details
        case .agent(let agent): agent.task
        case .worktree(let tree): tree.location?.directory ?? title
        case .gitChanges(let changes): changes.directory ?? title
        case .branch: title
        }
    }
}

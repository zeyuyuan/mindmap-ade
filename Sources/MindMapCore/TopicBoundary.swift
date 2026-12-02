import Foundation

/// A consecutive range of sibling branches. Membership follows the topics across layout changes.
public struct TopicBoundary: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var parentID: UUID?
    public var members: [UUID]
    public var title: String

    public init(id: UUID = UUID(), parentID: UUID?, members: [UUID], title: String = "") {
        self.id = id
        self.parentID = parentID
        self.members = members
        self.title = title
    }
}

public typealias BoundaryEdit = BoardItemEdit<TopicBoundary>

extension MindMapBoard {
    public func boundaryMembers(for selection: Set<UUID>) -> [UUID]? {
        guard let first = selection.first, let node = nodes[first], node.content.kind != .note else { return nil }
        if selection.count == 1 { return [first] }
        // Independent roots are freely positioned and have no shared branch.
        guard let parent = parents[first], let siblings = siblingsOnBranchSide(of: first, under: parent),
            let start = siblings.firstIndex(where: selection.contains),
            siblings.count - start >= selection.count
        else { return nil }
        let range = siblings[start..<(start + selection.count)]
        return range.allSatisfy(selection.contains) ? Array(range) : nil
    }

    public func siblingsOnBranchSide(of id: UUID, under parent: UUID) -> [UUID]? {
        guard let owner = nodes[parent] else { return nil }
        guard let side = mainBranchSide(id, under: parent), let config = owner.branchLayout else {
            return owner.children
        }
        return owner.children.filter { config.sides[$0] == side }
    }

    public func addingBoundary(around selection: Set<UUID>) -> (edit: BoardEdit?, id: UUID)? {
        guard let members = boundaryMembers(for: selection), let first = members.first else { return nil }
        if let existing = boundaries.values.first(where: { $0.members == members }) { return (nil, existing.id) }
        let boundary = TopicBoundary(parentID: parents[first], members: members)
        return (BoardEdit(boundaries: [.put(boundary)]), boundary.id)
    }

    public func titlingBoundary(_ id: UUID, with text: String) -> BoardEdit? {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var boundary = boundaries[id], boundary.title != title else { return nil }
        boundary.title = title
        return BoardEdit(boundaries: [.put(boundary)])
    }

    public func removingBoundary(_ id: UUID) -> BoardEdit? {
        boundaries[id] == nil ? nil : BoardEdit(boundaries: [.remove(id)])
    }

    /// Keep the original sibling range when a member leaves, or follow it when the whole group moves.
    func reconciled(_ boundary: TopicBoundary) -> TopicBoundary? {
        let live = boundary.members.filter { nodes[$0].map { $0.content.kind != .note } == true }
        guard let first = live.first else { return nil }
        let parent = live.contains { parents[$0] == boundary.parentID } ? boundary.parentID : parents[first]
        let remaining = live.filter { parents[$0] == parent }
        var updated = boundary
        updated.parentID = parent
        if remaining.count == 1 {
            updated.members = remaining
        } else {
            let siblings = parent.flatMap { siblingsOnBranchSide(of: remaining[0], under: $0) } ?? roots.map(\.id)
            let ids = Set(remaining)
            guard let first = siblings.firstIndex(where: ids.contains),
                let last = siblings.lastIndex(where: ids.contains)
            else { return nil }
            updated.members = Array(siblings[first...last].filter { nodes[$0]?.content.kind != .note })
        }
        return updated
    }
}

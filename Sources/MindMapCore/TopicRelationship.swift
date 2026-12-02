import Foundation

/// An arrow between two topics on one board, independent of their positions in the tree.
public struct TopicRelationship: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var source: UUID
    public var target: UUID
    public var label: String
    /// World-space displacement of the curve's handle from the midpoint between the facing card edges.
    public var bend: CGSize?

    public init(id: UUID = UUID(), source: UUID, target: UUID, label: String = "", bend: CGSize? = nil) {
        self.id = id
        self.source = source
        self.target = target
        self.label = label
        self.bend = bend
    }

    var hasValidBend: Bool { bend.map { $0.width.isFinite && $0.height.isFinite } ?? true }
}

public enum BoardItemEdit<Item: Identifiable & Sendable>: Sendable where Item.ID == UUID {
    case put(Item)
    case remove(UUID)

    var id: UUID {
        switch self {
        case .put(let item): item.id
        case .remove(let id): id
        }
    }
}

public typealias RelationshipEdit = BoardItemEdit<TopicRelationship>

extension MindMapBoard {
    public func relationship(between first: UUID, and second: UUID) -> TopicRelationship? {
        relationships.values.first {
            ($0.source == first && $0.target == second) || ($0.source == second && $0.target == first)
        }
    }

    public func supportsRelationship(at id: UUID) -> Bool {
        guard let node = nodes[id] else { return false }
        return node.content.kind != .note
    }

    public func connecting(_ source: UUID, to target: UUID) -> (edit: BoardEdit, id: UUID)? {
        guard source != target, supportsRelationship(at: source), supportsRelationship(at: target),
            relationship(between: source, and: target) == nil
        else { return nil }
        let arrow = TopicRelationship(source: source, target: target)
        return (BoardEdit(relationships: [.put(arrow)]), arrow.id)
    }

    public func labelingRelationship(_ id: UUID, with label: String) -> BoardEdit? {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var arrow = relationships[id], arrow.label != label else { return nil }
        arrow.label = label
        return BoardEdit(relationships: [.put(arrow)])
    }

    public func reversingRelationship(_ id: UUID) -> BoardEdit? {
        guard var arrow = relationships[id] else { return nil }
        (arrow.source, arrow.target) = (arrow.target, arrow.source)
        return BoardEdit(relationships: [.put(arrow)])
    }

    public func bendingRelationship(_ id: UUID, to offset: CGSize?) -> BoardEdit? {
        guard var arrow = relationships[id], arrow.bend != offset else { return nil }
        arrow.bend = offset
        guard arrow.hasValidBend else { return nil }
        return BoardEdit(relationships: [.put(arrow)])
    }

    public func removingRelationship(_ id: UUID) -> BoardEdit? {
        relationships[id] == nil ? nil : BoardEdit(relationships: [.remove(id)])
    }
}

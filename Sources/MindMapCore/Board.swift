import BlockDocuments
import CoreGraphics
import Foundation

public struct MapNode: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// Plain text is also the searchable projection of a structured document.
    public var text: String {
        didSet { document = nil }
    }
    public private(set) var document: BlockDocument?
    public var children: [UUID]
    public var isCollapsed: Bool
    public var branchLayout: BranchLayout?
    public var content: NodeContent
    /// Older archives can contain markers on sticky notes. Keep them when round-tripping the archive.
    public var markers = NodeMarkers()

    public init(
        id: UUID = UUID(), text: String = "", children: [UUID] = [], isCollapsed: Bool = false,
        content: NodeContent = .text
    ) {
        self.id = id
        self.text = text
        self.children = children
        self.isCollapsed = isCollapsed
        self.content = content
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, children, isCollapsed, content, document, markers, branchLayout
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        markers = try values.decodeIfPresent(NodeMarkers.self, forKey: .markers) ?? NodeMarkers()
        document = try values.decodeIfPresent(BlockDocument.self, forKey: .document)
        text = try document?.plainText ?? values.decode(String.self, forKey: .text)
        children = try values.decode([UUID].self, forKey: .children)
        isCollapsed = try values.decode(Bool.self, forKey: .isCollapsed)
        branchLayout = try values.decodeIfPresent(BranchLayout.self, forKey: .branchLayout)
        content = try values.decodeIfPresent(NodeContent.self, forKey: .content) ?? .text
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if !markers.isEmpty { try values.encode(markers, forKey: .markers) }
        try values.encode(id, forKey: .id)
        try values.encode(children, forKey: .children)
        try values.encode(isCollapsed, forKey: .isCollapsed)
        try values.encodeIfPresent(branchLayout, forKey: .branchLayout)
        try values.encode(content, forKey: .content)
        if let document {
            try values.encode(document, forKey: .document)
        } else {
            try values.encode(text, forKey: .text)
        }
    }

    public func withDocument(_ value: BlockDocument) -> Self {
        var node = self
        node.text = value.plainText
        node.document = value
        return node
    }

    public var editableDocument: BlockDocument {
        document ?? BlockDocument(plainText: text)
    }

    public var title: String {
        switch content {
        case .text:
            return text.isEmpty ? "New topic" : text
        case .note:
            return text.isEmpty ? "Empty note" : text
        case .project(let value):
            let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
            let directory = value.location?.directory ?? value.directory
            return directory.isEmpty ? "Choose a project" : URL(fileURLWithPath: directory).lastPathComponent
        case .branch(let value):
            return value.name.isEmpty ? "Choose a branch" : value.name
        case .worktree(let value):
            if let location = value.location { return location.revisionLabel }
            if value.choice.mode == .existing { return "Choose a worktree" }
            let branch = value.choice.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            return branch.isEmpty ? "New Worktree" : branch
        case .agent(let value):
            let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
            let line = value.task.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces)
            return line.flatMap { $0.isEmpty ? nil : String($0.prefix(100)) } ?? "New conversation"
        case .gitChanges(let value):
            if let directory = value.directory, !directory.isEmpty {
                let name = URL(fileURLWithPath: directory).lastPathComponent
                if !name.isEmpty { return name }
            }
            return "Git Changes"
        }
    }

    public var detail: String? {
        switch content {
        case .text, .note, .branch: nil
        case .project(let value):
            value.location == nil ? "Draft" : nil
        case .worktree(let value):
            value.location.map { $0.isPrimary ? "Main worktree · \($0.name)" : "Worktree · \($0.name)" }
                ?? "Worktree · Draft"
        case .agent(let value):
            value.isConfigured ? "Agent · \(value.cli.title)" : "Agent · Draft"
        case .gitChanges(let value):
            value.directory == nil ? "Git" : "Git Changes"
        }
    }

}

public struct RootPlacement: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var position: CGPoint

    public init(id: UUID, position: CGPoint = .zero) {
        self.id = id
        self.position = position
    }
}

public struct NodeReplacement: Sendable {
    public let id: UUID
    public let node: MapNode?

    public init(id: UUID, node: MapNode?) {
        self.id = id
        self.node = node
    }
}

/// An undoable delta. Removed subtrees are retained only by their undo entry.
public struct BoardEdit: Sendable {
    public var nodes: [NodeReplacement]
    public var roots: [RootPlacement]?
    public var name: String?
    public var relationships: [RelationshipEdit]
    public var boundaries: [BoundaryEdit]

    public init(
        nodes: [NodeReplacement] = [], roots: [RootPlacement]? = nil, name: String? = nil,
        relationships: [RelationshipEdit] = [], boundaries: [BoundaryEdit] = []
    ) {
        self.nodes = nodes
        self.roots = roots
        self.name = name
        self.relationships = relationships
        self.boundaries = boundaries
    }
}

public enum BoardValidationError: Error, Equatable {
    case invalidStructure
}

public struct MindMapBoard: Identifiable, Codable, Equatable, Sendable {
    public static let maximumNodeCount = 100_000

    public var id: UUID
    public var name: String
    public private(set) var roots: [RootPlacement]
    public private(set) var nodes: [UUID: MapNode]
    public private(set) var relationships: [UUID: TopicRelationship] = [:]
    public private(set) var boundaries: [UUID: TopicBoundary] = [:]
    private var parentIndex: [UUID: UUID] = [:]
    public private(set) var customTags: [NodeTag] = []
    private var knownCustomTags: Set<NodeTag> = []
    private(set) var markedNodeCount = 0
    private(set) var multiIconNodeCount = 0
    private(set) var documentCount = 0
    public private(set) var branchLayoutCount = 0

    private enum CodingKeys: String, CodingKey { case id, name, roots, nodes, customTags, relationships, boundaries }

    public init(id: UUID = UUID(), name: String = "Untitled", root: MapNode = MapNode()) {
        self.id = id
        self.name = name
        roots = [RootPlacement(id: root.id)]
        nodes = [root.id: root]
        registerTags(root.markers.tags)
        markedNodeCount = root.markers.isEmpty ? 0 : 1
        multiIconNodeCount = root.markers.icons.count > 1 ? 1 : 0
        documentCount = root.document == nil ? 0 : 1
        branchLayoutCount = root.branchLayout == nil ? 0 : 1
        for child in root.children { parentIndex[child] = root.id }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        roots = try container.decode([RootPlacement].self, forKey: .roots)
        nodes = try container.decode([UUID: MapNode].self, forKey: .nodes)
        for arrow in try container.decodeIfPresent([TopicRelationship].self, forKey: .relationships) ?? [] {
            guard relationships.updateValue(arrow, forKey: arrow.id) == nil else {
                throw BoardValidationError.invalidStructure
            }
        }
        for boundary in try container.decodeIfPresent([TopicBoundary].self, forKey: .boundaries) ?? [] {
            guard boundaries.updateValue(boundary, forKey: boundary.id) == nil else {
                throw BoardValidationError.invalidStructure
            }
        }
        registerTags(try container.decodeIfPresent([NodeTag].self, forKey: .customTags) ?? [])
        for node in nodes.values {
            if !node.markers.isEmpty { markedNodeCount += 1 }
            if node.markers.icons.count > 1 { multiIconNodeCount += 1 }
            registerTags(node.markers.tags)
            if node.document != nil { documentCount += 1 }
            if node.branchLayout != nil { branchLayoutCount += 1 }
            for child in node.children { parentIndex[child] = node.id }
        }
    }

    public var parents: [UUID: UUID] { parentIndex }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(roots, forKey: .roots)
        try container.encode(nodes, forKey: .nodes)
        if !relationships.isEmpty { try container.encode(Array(relationships.values), forKey: .relationships) }
        if !boundaries.isEmpty { try container.encode(Array(boundaries.values), forKey: .boundaries) }
        if !customTags.isEmpty { try container.encode(customTags, forKey: .customTags) }
    }

    private mutating func registerTags(_ tags: [NodeTag]) {
        for tag in tags where tag.isCustom && knownCustomTags.insert(tag).inserted { customTags.append(tag) }
    }

    public func descendants(of id: UUID) -> Set<UUID> {
        var result = Set<UUID>()
        var pending = [id]
        while let current = pending.popLast() {
            guard result.insert(current).inserted, let node = nodes[current] else { continue }
            pending.append(contentsOf: node.children)
        }
        return result
    }

    public func validated() throws -> Self {
        guard !roots.isEmpty, nodes.count <= Self.maximumNodeCount else { throw BoardValidationError.invalidStructure }
        var visited = Set<UUID>()
        var pending = roots.map(\.id)
        guard roots.allSatisfy({ $0.position.x.isFinite && $0.position.y.isFinite }) else {
            throw BoardValidationError.invalidStructure
        }
        while let id = pending.popLast() {
            guard visited.insert(id).inserted, let node = nodes[id], node.id == id else {
                throw BoardValidationError.invalidStructure
            }
            if node.content.kind == .note && (parents[id] != nil || !node.children.isEmpty) {
                throw BoardValidationError.invalidStructure
            }
            if let layout = node.branchLayout,
                node.content.kind == .note || layout.sides.count != node.children.count
                    || !node.children.allSatisfy({ layout.sides[$0] != nil })
            {
                throw BoardValidationError.invalidStructure
            }
            pending.append(contentsOf: node.children)
        }
        guard visited.count == nodes.count else { throw BoardValidationError.invalidStructure }
        var pairs = Set<Set<UUID>>()
        for arrow in relationships.values {
            guard arrow.hasValidBend, arrow.source != arrow.target, supportsRelationship(at: arrow.source),
                supportsRelationship(at: arrow.target), pairs.insert([arrow.source, arrow.target]).inserted
            else { throw BoardValidationError.invalidStructure }
        }
        guard boundaries.values.allSatisfy({ reconciled($0) == $0 }) else {
            throw BoardValidationError.invalidStructure
        }
        return self
    }

    @discardableResult
    public mutating func apply(_ edit: BoardEdit, branchHeights: [UUID: CGFloat] = [:]) -> BoardEdit {
        var inverse = BoardEdit(
            nodes: edit.nodes.map { NodeReplacement(id: $0.id, node: nodes[$0.id]) },
            roots: edit.roots == nil ? nil : roots,
            name: edit.name == nil ? nil : name
        )
        let linkChanges = edit.nodes.filter { (nodes[$0.id]?.children ?? []) != ($0.node?.children ?? []) }
        var changedSiblingLists = Set<UUID?>()
        var changingRootRole: [UUID: MapNode] = [:]
        if !boundaries.isEmpty {
            for replacement in linkChanges { changedSiblingLists.insert(replacement.id) }
            if let nextRoots = edit.roots {
                changedSiblingLists.insert(nil)
                if branchLayoutCount > 0 {
                    for id in Set(roots.map(\.id)).symmetricDifference(nextRoots.map(\.id)) {
                        if let node = nodes[id], node.branchLayout?.style == .bothSides {
                            changingRootRole[id] = node
                            changedSiblingLists.insert(id)
                        }
                    }
                }
            }
            for replacement in edit.nodes where replacement.node?.content.kind == .note {
                if let previous = nodes[replacement.id], previous.content.kind != .note {
                    changedSiblingLists.insert(parentIndex[replacement.id])
                }
            }
        }
        for replacement in linkChanges {
            for child in nodes[replacement.id]?.children ?? [] where parentIndex[child] == replacement.id {
                parentIndex.removeValue(forKey: child)
            }
        }
        var layoutOwners = Set(changingRootRole.keys)
        var flattenWhenAttached = Set(changingRootRole.keys)
        for replacement in edit.nodes {
            changingRootRole.removeValue(forKey: replacement.id)
            let oldLayout = nodes[replacement.id]?.branchLayout
            let newLayout = replacement.node?.branchLayout
            if oldLayout != nil { branchLayoutCount -= 1 }
            if newLayout != nil {
                branchLayoutCount += 1
                if nodes[replacement.id] == nil, newLayout?.style == .bothSides {
                    flattenWhenAttached.insert(replacement.id)
                }
                if oldLayout != newLayout || nodes[replacement.id]?.children != replacement.node?.children {
                    layoutOwners.insert(replacement.id)
                }
            }
            if !boundaries.isEmpty, oldLayout != newLayout { changedSiblingLists.insert(replacement.id) }
            let old = nodes[replacement.id]?.markers
            let new = replacement.node?.markers
            if old?.isEmpty == false { markedNodeCount -= 1 }
            if new?.isEmpty == false { markedNodeCount += 1 }
            if (old?.icons.count ?? 0) > 1 { multiIconNodeCount -= 1 }
            if (new?.icons.count ?? 0) > 1 { multiIconNodeCount += 1 }
            if let tags = new?.tags, !tags.isEmpty, tags != old?.tags {
                registerTags(tags)
            }
            if nodes[replacement.id]?.document != nil { documentCount -= 1 }
            if replacement.node?.document != nil { documentCount += 1 }
            nodes[replacement.id] = replacement.node
        }
        for replacement in linkChanges {
            for child in replacement.node?.children ?? [] { parentIndex[child] = replacement.id }
        }
        if let value = edit.roots { roots = value }
        if !layoutOwners.isEmpty {
            let explicit = Set(edit.boundaries.map(\.id))
            var ranges: [UUID: [[UUID]]] = [:]
            func collect(_ group: TopicBoundary) {
                guard group.members.count > 1 else { return }
                var members: [UUID: [UUID]] = [:]
                for id in group.members {
                    if let owner = parentIndex[id], layoutOwners.contains(owner) {
                        members[owner, default: []].append(id)
                    }
                }
                for (owner, ids) in members where ids.count > 1 { ranges[owner, default: []].append(ids) }
            }
            for group in boundaries.values where !explicit.contains(group.id) { collect(group) }
            for case .put(let group) in edit.boundaries { collect(group) }
            for id in layoutOwners {
                guard var node = nodes[id], var config = node.branchLayout else { continue }
                let groups = ranges[id] ?? []
                if parentIndex[id] != nil, flattenWhenAttached.contains(id), !groups.isEmpty {
                    node.children = BranchLayout.groups(node.children, boundedBy: groups).flatMap { $0 }
                }
                // Stored sides are bookmarks while a tree is single-column or attached under another topic.
                let split = parentIndex[id] == nil && config.style == .bothSides
                config.assign(
                    node.children, boundaries: split ? groups : [], height: { branchSpan($0, measured: branchHeights) })
                node.branchLayout = config
                if let old = changingRootRole[id], old != node {
                    inverse.nodes.append(.init(id: id, node: old))
                }
                nodes[id] = node
            }
        }
        if let value = edit.name { name = value }
        var changes = edit.relationships
        if !relationships.isEmpty {
            let removed = Set(edit.nodes.lazy.filter { $0.node == nil || $0.node?.content.kind == .note }.map(\.id))
            if !removed.isEmpty {
                let explicit = Set(changes.map(\.id))
                for arrow in relationships.values
                where !explicit.contains(arrow.id)
                    && (removed.contains(arrow.source) || removed.contains(arrow.target))
                {
                    changes.append(.remove(arrow.id))
                }
            }
        }
        for change in changes {
            let id = change.id
            let previous = relationships[id]
            switch change {
            case .put(let arrow):
                // An endpoint may have disappeared outside the undo history (for example, a Git Changes card).
                guard arrow.hasValidBend, arrow.source != arrow.target, supportsRelationship(at: arrow.source),
                    supportsRelationship(at: arrow.target), previous != arrow
                else { continue }
                relationships[id] = arrow
            case .remove:
                guard previous != nil else { continue }
                relationships.removeValue(forKey: id)
            }
            inverse.relationships.append(previous.map(RelationshipEdit.put) ?? .remove(id))
        }
        inverse.relationships.reverse()
        inverse.boundaries = applyBoundaryChanges(edit.boundaries, changedParents: changedSiblingLists)
        return inverse
    }

    private mutating func applyBoundaryChanges(_ edits: [BoundaryEdit], changedParents: Set<UUID?>) -> [BoundaryEdit] {
        var inverse: [BoundaryEdit] = []
        if !changedParents.isEmpty {
            let explicit = Set(edits.map(\.id))
            for group in boundaries.values where changedParents.contains(group.parentID) && !explicit.contains(group.id)
            {
                let next = reconciled(group)
                guard next != group else { continue }
                boundaries[group.id] = next
                inverse.append(.put(group))
            }
        }
        for change in edits {
            let previous = boundaries[change.id]
            let next: TopicBoundary?
            switch change {
            case .put(let group): next = reconciled(group)
            case .remove: next = nil
            }
            guard next != previous else { continue }
            boundaries[change.id] = next
            inverse.append(previous.map(BoundaryEdit.put) ?? .remove(change.id))
        }
        return inverse.reversed()
    }

    public func inserting(
        text: String = "", parent: UUID?, after sibling: UUID? = nil, position: CGPoint = .zero
    ) -> (edit: BoardEdit, id: UUID)? {
        inserting(MapNode(text: text), parent: parent, after: sibling, position: position)
    }

    public func inserting(
        _ node: MapNode, parent: UUID?, after sibling: UUID? = nil, at explicitIndex: Int? = nil,
        position: CGPoint = .zero
    ) -> (edit: BoardEdit, id: UUID)? {
        guard nodes[node.id] == nil, node.children.isEmpty, permitsResource(node.content, under: parent) else {
            return nil
        }
        var changes = [NodeReplacement(id: node.id, node: node)]
        if let parent {
            guard var owner = nodes[parent] else { return nil }
            let index =
                explicitIndex.map { min(max(0, $0), owner.children.count) }
                ?? sibling.flatMap { owner.children.firstIndex(of: $0).map { $0 + 1 } }
                ?? owner.children.count
            owner.children.insert(node.id, at: index)
            owner.isCollapsed = false
            changes.append(NodeReplacement(id: parent, node: owner))
            return (BoardEdit(nodes: changes), node.id)
        }
        var nextRoots = roots
        let index =
            explicitIndex.map { min(max(0, $0), nextRoots.count) }
            ?? sibling.flatMap { id in nextRoots.firstIndex { $0.id == id }.map { $0 + 1 } }
            ?? nextRoots.count
        nextRoots.insert(RootPlacement(id: node.id, position: position), at: index)
        return (BoardEdit(nodes: changes, roots: nextRoots), node.id)
    }

    public func replacingText(_ id: UUID, with text: String) -> BoardEdit? {
        guard var node = nodes[id], !node.content.kind.isResource, node.text != text else { return nil }
        node.text = text
        return BoardEdit(nodes: [NodeReplacement(id: id, node: node)])
    }

    public func replacingContent(_ id: UUID, with content: NodeContent) -> BoardEdit? {
        guard var node = nodes[id], node.content.kind == content.kind, node.content != content else { return nil }
        node.content = content
        return BoardEdit(nodes: [NodeReplacement(id: id, node: node)])
    }

    /// Insert a configured resource in the child's existing slot, including root placement.
    public func insertingParent(_ parent: MapNode, above childID: UUID) -> BoardEdit? {
        guard nodes[parent.id] == nil, parent.children.isEmpty,
            canInsertResourceParent(parent.content, above: childID)
        else { return nil }
        var parent = parent
        parent.children = [childID]
        parent.isCollapsed = false
        var changes = [NodeReplacement(id: parent.id, node: parent)]
        if let ownerID = parents[childID], var owner = nodes[ownerID],
            let index = owner.children.firstIndex(of: childID)
        {
            owner.children[index] = parent.id
            if let side = owner.branchLayout?.sides[childID] { owner.branchLayout?.sides[parent.id] = side }
            changes.append(NodeReplacement(id: ownerID, node: owner))
            return BoardEdit(nodes: changes)
        }
        guard let index = roots.firstIndex(where: { $0.id == childID }) else { return nil }
        var placements = roots
        placements[index].id = parent.id
        return BoardEdit(nodes: changes, roots: placements)
    }

    public func togglingCollapse(_ id: UUID) -> BoardEdit? {
        guard var node = nodes[id], !node.children.isEmpty else { return nil }
        node.isCollapsed.toggle()
        return BoardEdit(nodes: [NodeReplacement(id: id, node: node)])
    }

    public func deleting(_ ids: Set<UUID>) -> BoardEdit? {
        let selected = ids.intersection(nodes.keys)
        guard !selected.isEmpty else { return nil }
        var removed = Set<UUID>()
        var pending = Array(selected)
        while let id = pending.popLast() {
            guard removed.insert(id).inserted else { continue }
            pending.append(contentsOf: nodes[id]?.children ?? [])
        }
        let parentIndex = parents
        var changedParents = Set<UUID>()
        for id in removed {
            if let parent = parentIndex[id], !removed.contains(parent) { changedParents.insert(parent) }
        }
        var changes = removed.map { NodeReplacement(id: $0, node: nil) }
        for id in changedParents {
            guard var node = nodes[id] else { continue }
            node.children.removeAll { removed.contains($0) }
            if node.children.isEmpty { node.isCollapsed = false }
            changes.append(NodeReplacement(id: id, node: node))
        }
        var nextRoots = roots.filter { !removed.contains($0.id) }
        if nextRoots.isEmpty {
            let root = MapNode()
            changes.append(NodeReplacement(id: root.id, node: root))
            nextRoots = [RootPlacement(id: root.id, position: roots.first?.position ?? .zero)]
        }
        return BoardEdit(nodes: changes, roots: nextRoots)
    }

    /// A nil parent detaches the subtree as a new root; indices refer to the destination after removal.
    public func moving(_ id: UUID, to parent: UUID?, at index: Int? = nil, position: CGPoint = .zero) -> BoardEdit? {
        movingBranches(
            [id], to: parent, at: parent == nil ? index ?? roots.count : index,
            positions: parent == nil ? [id: position] : [:])
    }

    public func movingRoot(_ id: UUID, to position: CGPoint) -> BoardEdit? {
        guard let index = roots.firstIndex(where: { $0.id == id }), roots[index].position != position else {
            return nil
        }
        var next = roots
        next[index].position = position
        return BoardEdit(roots: next)
    }

    /// Returns the selected branches in document order, omitting descendants of selected ancestors.
    public func topLevelSelection(_ selection: Set<UUID>) -> [UUID] {
        guard !selection.isEmpty else { return [] }
        if selection.count == 1, let id = selection.first { return nodes[id] == nil ? [] : [id] }
        var result: [UUID] = []
        var pending = roots.reversed().map(\.id)
        while let id = pending.popLast() {
            guard let node = nodes[id] else { continue }
            if selection.contains(id) {
                result.append(id)
            } else {
                pending.append(contentsOf: node.children.reversed())
            }
        }
        return result
    }

    /// Moves a selection atomically; nil-parent drops preserve the positions and order of existing roots.
    public func movingBranches(
        _ selection: Set<UUID>, to parent: UUID?, at index: Int? = nil, positions: [UUID: CGPoint] = [:],
        on side: BranchSide? = nil
    ) -> BoardEdit? {
        let ids = topLevelSelection(selection)
        guard !ids.isEmpty else { return nil }
        let moving = Set(ids)
        if let parent {
            guard let owner = nodes[parent], owner.content.kind != .note,
                !ids.contains(where: { nodes[$0]?.content.kind == .note })
            else { return nil }
            var ancestor: UUID? = parent
            while let current = ancestor {
                guard !moving.contains(current) else { return nil }
                ancestor = parentIndex[current]
            }
        }
        let reparented = ids.filter { parentIndex[$0] != parent }
        guard resourceMoveProblem(for: resources(in: reparented), to: parent) == nil else { return nil }
        let oldParents = Set(ids.compactMap { parentIndex[$0] })
        var replacements: [UUID: MapNode] = [:]
        for id in oldParents {
            guard var node = nodes[id] else { continue }
            node.children.removeAll { moving.contains($0) }
            if node.children.isEmpty { node.isCollapsed = false }
            replacements[id] = node
        }
        var nextRoots = roots
        if let parent, var owner = replacements[parent] ?? nodes[parent] {
            let destination = min(max(0, index ?? owner.children.count), owner.children.count)
            owner.children.insert(contentsOf: ids, at: destination)
            owner.isCollapsed = false
            if let side, layoutStyle(ofRoot: parent) == .bothSides {
                for id in ids { owner.branchLayout?.sides[id] = side }
            }
            replacements[parent] = owner
            nextRoots.removeAll { moving.contains($0.id) }
        } else if let index {
            nextRoots.removeAll { moving.contains($0.id) }
            let originalPositions = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0.position) })
            let placements = ids.map {
                RootPlacement(id: $0, position: positions[$0] ?? originalPositions[$0] ?? .zero)
            }
            nextRoots.insert(contentsOf: placements, at: min(max(0, index), nextRoots.count))
        } else {
            let existingRoots = Set(roots.map(\.id))
            for offset in nextRoots.indices where moving.contains(nextRoots[offset].id) {
                if let position = positions[nextRoots[offset].id] { nextRoots[offset].position = position }
            }
            for id in ids where !existingRoots.contains(id) {
                nextRoots.append(RootPlacement(id: id, position: positions[id] ?? .zero))
            }
        }
        let changes = replacements.compactMap { id, node in
            nodes[id] == node ? nil : NodeReplacement(id: id, node: node)
        }
        guard !changes.isEmpty || nextRoots != roots else { return nil }
        return BoardEdit(nodes: changes, roots: nextRoots == roots ? nil : nextRoots)
    }
}

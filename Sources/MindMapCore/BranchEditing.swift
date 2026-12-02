import Foundation

extension MindMapBoard {
    /// Keep each selected branch once, including children hidden by a fold.
    public func copiedBranches(_ selection: Set<UUID>) -> MindMapBoard? {
        var ids = topLevelSelection(selection)
        guard let first = ids.first else { return nil }
        if ids.count > 1, !boundaries.isEmpty {
            let selectedRoots = Set(ids)
            let ranges = boundaries.values.filter {
                $0.members.count > 1 && $0.members.allSatisfy(selectedRoots.contains)
            }.map(\.members)
            if !ranges.isEmpty { ids = BranchLayout.groups(ids, boundedBy: ranges).flatMap { $0 } }
        }
        var copies: [NodeReplacement] = []
        var stack = ids
        while let id = stack.popLast(), let node = nodes[id] {
            copies.append(NodeReplacement(id: id, node: node))
            stack.append(contentsOf: node.children)
        }
        let copiedIDs = Set(copies.map(\.id))
        let internalArrows = relationships.values.filter {
            copiedIDs.contains($0.source) && copiedIDs.contains($0.target)
        }
        let internalBoundaries = boundaries.values.filter { $0.members.allSatisfy(copiedIDs.contains) }
        // A nested topic can become a two-sided root on the clipboard. Assign its columns with its boundaries present.
        var forest = MindMapBoard(root: MapNode(id: first))
        forest.apply(
            BoardEdit(
                nodes: copies, roots: ids.map { RootPlacement(id: $0) },
                relationships: internalArrows.map(RelationshipEdit.put),
                boundaries: internalBoundaries.map(BoundaryEdit.put)))
        return forest
    }

    public var textOutline: String {
        var lines: [String] = []
        var stack = roots.reversed().map { ($0.id, 0) }
        while let (id, depth) = stack.popLast(), let node = nodes[id] {
            // Keep the external text representation bounded even for very deep trees.
            let indent = String(repeating: "\t", count: min(depth, 64))
            let title = node.content.kind == .note ? node.editableDocument.markdown : node.title
            lines.append(indent + title.replacingOccurrences(of: "\n", with: "\n" + indent))
            stack.append(contentsOf: node.children.reversed().map { ($0, depth + 1) })
        }
        return lines.joined(separator: "\n")
    }

    public func pastingBranches(
        _ forest: MindMapBoard, under parent: UUID?, rootPositions: [UUID: CGPoint] = [:]
    ) throws -> (edit: BoardEdit, ids: [UUID]) {
        _ = try forest.validated()
        return try insertingBranches(forest, at: .under(parent), rootPositions: rootPositions)
    }

    public func duplicatingBranches(_ selection: Set<UUID>, rootPositions: [UUID: CGPoint]) throws
        -> (edit: BoardEdit, ids: [UUID])?
    {
        guard let forest = copiedBranches(selection) else { return nil }
        return try insertingBranches(forest, at: .besideOriginals, rootPositions: rootPositions)
    }

    public func receivingBranches(
        _ forest: MindMapBoard, from source: MindMapBoard, under parent: UUID?, rootPositions: [UUID: CGPoint]
    ) throws -> (edit: BoardEdit, ids: [UUID]) {
        let resources = source.resources(in: forest.roots.map(\.id))
        if let problem = resourceMoveProblem(for: resources, to: parent, from: source) { throw problem }
        guard forest.nodes.keys.allSatisfy({ nodes[$0] == nil }),
            forest.relationships.keys.allSatisfy({ relationships[$0] == nil }),
            forest.boundaries.keys.allSatisfy({ boundaries[$0] == nil })
        else { throw BranchPasteError.incompatibleLocation }
        return try insertingBranches(forest, at: .under(parent), rootPositions: rootPositions, retainingIDs: true)
    }

    public func pastingMove(_ ids: [UUID], under parent: UUID?, rootPositions: [UUID: CGPoint]) throws -> BoardEdit? {
        let branches = Set(ids.filter { parent == nil || nodes[$0]?.content.kind != .note })
        var ancestor = parent
        while let id = ancestor {
            guard !branches.contains(id) else { throw BranchPasteError.descendantDestination }
            ancestor = parents[id]
        }
        var edit = movingBranches(branches, to: parent, positions: rootPositions)
        if edit == nil, let problem = resourceMoveProblem(for: resources(in: Array(branches)), to: parent) {
            throw problem
        }
        if parent != nil, !rootPositions.isEmpty {
            var next = edit?.roots ?? roots
            for index in next.indices {
                if let position = rootPositions[next[index].id] { next[index].position = position }
            }
            if next != roots {
                if edit == nil { edit = BoardEdit() }
                edit?.roots = next
            }
        }
        return edit
    }

    private enum BranchInsertion {
        case under(UUID?)
        case besideOriginals
    }

    private func insertingBranches(
        _ forest: MindMapBoard, at destination: BranchInsertion, rootPositions: [UUID: CGPoint],
        retainingIDs: Bool = false
    ) throws -> (edit: BoardEdit, ids: [UUID]) {
        guard forest.nodes.count <= Self.maximumNodeCount - nodes.count else { throw BranchPasteError.topicLimit }
        // A changes card tracks its own worktree. Copy its owner to retain that binding.
        guard !forest.roots.contains(where: { forest.nodes[$0.id]?.content.kind == .gitChanges }) else {
            throw BranchPasteError.missingCopiedWorktree
        }
        let ids = Dictionary(uniqueKeysWithValues: forest.nodes.keys.map { ($0, retainingIDs ? $0 : UUID()) })
        var tagReplacements: [NodeTag: NodeTag] = [:]
        for tag in forest.customTags {
            if let existing = self.tag(named: tag.name), existing != tag { tagReplacements[tag] = existing }
        }
        let changes = forest.nodes.values.map { original in
            var node = original
            node.id = ids[original.id]!
            node.children = original.children.map { ids[$0]! }
            if var layout = original.branchLayout {
                layout.sides = Dictionary(uniqueKeysWithValues: layout.sides.map { (ids[$0.key]!, $0.value) })
                node.branchLayout = layout
            }
            if !tagReplacements.isEmpty {
                node.markers.tags = node.markers.tags.map { tagReplacements[$0] ?? $0 }
            }
            if retainingIDs {
                if case .agent(var agent) = node.content, let source = agent.sourceTextID, ids[source] == nil {
                    agent.sourceTextID = nil
                    node.content = .agent(agent)
                }
                return NodeReplacement(id: node.id, node: node)
            }
            switch node.content {
            case .agent(var agent):
                agent.sourceTextID = agent.sourceTextID.flatMap { ids[$0] }
                agent.isConfigured = false
                agent.progress = nil
                agent.worktreeChoice.pendingPlan = nil
                node.content = .agent(agent)
            case .worktree(var worktree):
                worktree.choice.pendingPlan = nil
                if let location = worktree.location {
                    worktree.creationCommit = nil
                    worktree.choice = WorktreeChoice(mode: .existing)
                    worktree.choice.existingDirectory = location.directory
                }
                node.content = .worktree(worktree)
            case .branch:
                node.text = original.title
                node.content = .text
            case .gitChanges(var topic):
                if topic.directory == nil, topic.baseCommit == nil,
                    let owner = forest.parents[original.id], case .worktree(let worktree) = forest.nodes[owner]?.content
                {
                    topic.baseCommit = worktree.creationCommit
                }
                node.content = .gitChanges(topic)
            case .text, .note, .project: break
            }
            return NodeReplacement(id: node.id, node: node)
        }
        let placements = forest.roots.map {
            RootPlacement(id: ids[$0.id]!, position: rootPositions[$0.id] ?? $0.position)
        }
        let notes = Set(forest.roots.compactMap { forest.nodes[$0.id]?.content.kind == .note ? ids[$0.id] : nil })
        let arrows = forest.relationships.values.map { arrow in
            RelationshipEdit.put(
                TopicRelationship(
                    id: retainingIDs ? arrow.id : UUID(), source: ids[arrow.source]!, target: ids[arrow.target]!,
                    label: arrow.label, bend: arrow.bend))
        }
        let groups = forest.boundaries.values.map { boundary in
            // A boundary on one of the copied roots acquires its actual parent when the edit is applied.
            return BoundaryEdit.put(
                TopicBoundary(
                    id: retainingIDs ? boundary.id : UUID(), parentID: boundary.parentID.flatMap { ids[$0] },
                    members: boundary.members.map { ids[$0]! }, title: boundary.title))
        }
        var edit = BoardEdit(nodes: changes, relationships: arrows, boundaries: groups)
        switch destination {
        case .under(let parent):
            try attachPastedRoots(placements, noteIDs: notes, under: parent, to: &edit)
        case .besideOriginals:
            let copies = Dictionary(uniqueKeysWithValues: zip(forest.roots.map(\.id), placements))
            for owner in Set(forest.roots.map { parents[$0.id] }) {
                if let owner, var node = nodes[owner] {
                    if var layout = node.branchLayout {
                        for child in node.children {
                            if let copy = copies[child] { layout.sides[copy.id] = layout.sides[child] }
                        }
                        node.branchLayout = layout
                    }
                    let split = layoutStyle(ofRoot: owner) == .bothSides ? node.branchLayout : nil
                    node.children = insertingCopies(
                        in: node.children, column: { split?.sides[$0] ?? .right }, after: { copies[$0]?.id })
                    edit.nodes.append(NodeReplacement(id: owner, node: node))
                } else {
                    edit.roots = insertingCopies(in: roots, after: { copies[$0.id] })
                }
            }
        }
        let resources = changes.compactMap(\.node).filter {
            $0.content.kind == .project || $0.content.kind == .worktree || $0.content.kind == .gitChanges
        }
        if !resources.isEmpty {
            var candidate = self
            candidate.apply(edit)
            for node in resources where !candidate.permitsResource(node.content, under: candidate.parents[node.id]) {
                throw BranchPasteError.incompatibleLocation
            }
        }
        return (edit, placements.map(\.id))
    }

    /// Keep an adjacent selection together so a copied boundary still encloses exactly its own members.
    private func insertingCopies<T>(
        in originals: [T], column: (T) -> BranchSide = { _ in .right }, after copy: (T) -> T?
    ) -> [T] {
        var lastSelected: [BranchSide: Int] = [:]
        var following: [Int: [T]] = [:]
        for index in originals.indices.reversed() {
            let original = originals[index]
            let side = column(original)
            if let duplicate = copy(original) {
                let last = lastSelected[side] ?? index
                lastSelected[side] = last
                following[last, default: []].append(duplicate)
            } else {
                lastSelected[side] = nil
            }
        }
        var result: [T] = []
        for (index, original) in originals.enumerated() {
            result.append(original)
            if let run = following[index] { result.append(contentsOf: run.reversed()) }
        }
        return result
    }

    public func deletingTopicKeepingChildren(_ id: UUID, positionRoots: ([UUID], CGPoint) -> [UUID: CGPoint]) throws
        -> BoardEdit?
    {
        guard let node = nodes[id], node.content.kind != .note else { return nil }
        if node.children.isEmpty { return deleting([id]) }
        let parent = parents[id]
        if let problem = resourceMoveProblem(for: resources(in: node.children), to: parent) { throw problem }
        var edit = BoardEdit(nodes: [NodeReplacement(id: id, node: nil)])
        if let parent, var owner = nodes[parent], let index = owner.children.firstIndex(of: id) {
            if let side = owner.branchLayout?.sides[id] {
                for child in node.children { owner.branchLayout?.sides[child] = side }
            }
            owner.children.replaceSubrange(index...index, with: node.children)
            edit.nodes.append(NodeReplacement(id: parent, node: owner))
        } else if let index = roots.firstIndex(where: { $0.id == id }) {
            let origin = roots[index].position
            let positions = positionRoots(node.children, origin)
            var next = roots
            next.replaceSubrange(
                index...index, with: node.children.map { RootPlacement(id: $0, position: positions[$0] ?? origin) })
            edit.roots = next
        } else {
            return nil
        }
        return edit
    }

    /// A root is level one. At a cutoff, preserve the fold choices deeper inside the hidden branch.
    public func showingLevels(_ levels: Int?, in branches: Set<UUID>? = nil) -> BoardEdit? {
        guard levels.map({ $0 > 0 }) ?? true else { return nil }
        let starts = branches.map(topLevelSelection) ?? roots.map(\.id)
        var pending = starts.map { (id: $0, level: 1) }
        var changes: [NodeReplacement] = []
        while let (id, level) = pending.popLast() {
            guard var node = nodes[id], !node.children.isEmpty else { continue }
            let fold = levels == level
            if node.isCollapsed != fold {
                node.isCollapsed = fold
                changes.append(NodeReplacement(id: id, node: node))
            }
            if !fold { pending.append(contentsOf: node.children.map { ($0, level + 1) }) }
        }
        return changes.isEmpty ? nil : BoardEdit(nodes: changes)
    }

    func attachPastedRoots(
        _ incoming: [RootPlacement], noteIDs: Set<UUID> = [], under parent: UUID?, to edit: inout BoardEdit
    ) throws {
        guard let parent else {
            edit.roots = roots + incoming
            return
        }
        guard var owner = nodes[parent] else { throw BoardValidationError.invalidStructure }
        guard owner.content.kind != .note else { throw BranchPasteError.incompatibleLocation }
        let children = incoming.map(\.id).filter { !noteIDs.contains($0) }
        if !children.isEmpty {
            owner.children.append(contentsOf: children)
            owner.isCollapsed = false
            edit.nodes.append(NodeReplacement(id: parent, node: owner))
        }
        if !noteIDs.isEmpty { edit.roots = roots + incoming.filter { noteIDs.contains($0.id) } }
    }

    /// The title takes the position of the first selected branch in document order.
    public func groupingBranches(_ selection: Set<UUID>) -> (edit: BoardEdit, id: UUID)? {
        let selected = topLevelSelection(selection)
        guard let first = selected.first,
            let insertion = inserting(
                parent: parents[first], after: first,
                position: roots.first(where: { $0.id == first })?.position ?? .zero)
        else { return nil }
        var candidate = self
        var initial = insertion.edit
        if let parent = parents[first], let side = mainBranchSide(first, under: parent),
            let index = initial.nodes.firstIndex(where: { $0.id == parent }), var owner = initial.nodes[index].node
        {
            owner.branchLayout?.sides[insertion.id] = side
            initial.nodes[index] = NodeReplacement(id: parent, node: owner)
        }
        candidate.apply(initial)
        guard let move = candidate.movingBranches(Set(selected), to: insertion.id) else { return nil }
        let replaced = Set(move.nodes.map(\.id))
        return (
            BoardEdit(
                nodes: initial.nodes.filter { !replaced.contains($0.id) } + move.nodes,
                roots: move.roots ?? insertion.edit.roots), insertion.id
        )
    }
}

public enum BranchPasteError: Error {
    case incompatibleLocation, missingCopiedWorktree, topicLimit, descendantDestination
}

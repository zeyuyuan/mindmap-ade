import Foundation

public enum BranchSide: String, Codable, Sendable {
    case left, right

    public func outerEdge(of frame: CGRect) -> CGFloat { self == .left ? frame.minX : frame.maxX }
    public func innerEdge(of frame: CGRect) -> CGFloat { self == .left ? frame.maxX : frame.minX }

    public func childX(width: CGFloat, of parent: CGRect) -> CGFloat {
        self == .left ? parent.minX - MapMetrics.horizontalGap - width : parent.maxX + MapMetrics.horizontalGap
    }
}

public enum TreeLayoutStyle: String, Codable, CaseIterable, Sendable {
    case right, bothSides
}

/// Directions belong to the root's immediate children. Deeper topics inherit the direction of their branch.
public struct BranchLayout: Codable, Equatable, Sendable {
    public var style: TreeLayoutStyle
    public var sides: [UUID: BranchSide]

    public init(style: TreeLayoutStyle, sides: [UUID: BranchSide] = [:]) {
        self.style = style
        self.sides = sides
    }

    /// Overlapping boundaries travel as one unit. Both units and their members retain document order.
    static func groups(_ children: [UUID], boundedBy ranges: [[UUID]]) -> [[UUID]] {
        guard !ranges.isEmpty else { return children.map { [$0] } }
        var neighbors: [UUID: [UUID]] = [:]
        for range in ranges {
            guard let first = range.first else { continue }
            for id in range.dropFirst() {
                neighbors[first, default: []].append(id)
                neighbors[id, default: []].append(first)
            }
        }
        var indices: [UUID: Int] = [:]
        var groups: [[UUID]] = []
        for child in children {
            if indices[child] == nil {
                let index = groups.count
                groups.append([])
                indices[child] = index
                var pending = [child]
                while let id = pending.popLast() {
                    for sibling in neighbors[id] ?? [] where indices[sibling] == nil {
                        indices[sibling] = index
                        pending.append(sibling)
                    }
                }
            }
            groups[indices[child]!].append(child)
        }
        return groups
    }

    mutating func assign(_ children: [UUID], boundaries: [[UUID]], height: (UUID) -> CGFloat) {
        if sides.count == children.count, children.allSatisfy({ sides[$0] != nil }),
            boundaries.allSatisfy({ group in
                guard let first = group.first else { return true }
                let side = sides[first]
                return group.dropFirst().allSatisfy { sides[$0] == side }
            })
        {
            return
        }
        let groups = Self.groups(children, boundedBy: boundaries)
        var assigned: [UUID: BranchSide] = [:]
        var pending: [(index: Int, height: CGFloat)] = []
        var left: CGFloat = 0
        var right: CGFloat = 0
        for (index, group) in groups.enumerated() {
            let span = group.reduce(CGFloat.zero) { $0 + height($1) + MapMetrics.verticalGap }
            if let pinned = group.first(where: { sides[$0] != nil }), let side = sides[pinned] {
                for id in group { assigned[id] = side }
                if side == .left { left += span } else { right += span }
            } else {
                pending.append((index, span))
            }
        }
        // Place the tallest new groups first. A tie starts on the traditional right side.
        pending.sort { $0.height == $1.height ? $0.index < $1.index : $0.height > $1.height }
        for item in pending {
            let side: BranchSide = left < right ? .left : .right
            for id in groups[item.index] { assigned[id] = side }
            if side == .left { left += item.height } else { right += item.height }
        }
        sides = assigned
    }
}

extension MindMapBoard {
    public func layoutStyle(ofRoot id: UUID) -> TreeLayoutStyle? {
        guard parents[id] == nil, let node = nodes[id], node.content.kind != .note else { return nil }
        return node.branchLayout?.style ?? .right
    }

    public func mainBranchSide(_ child: UUID, under root: UUID) -> BranchSide? {
        guard parents[root] == nil, let config = nodes[root]?.branchLayout, config.style == .bothSides else {
            return nil
        }
        return config.sides[child]
    }

    public func settingLayout(_ style: TreeLayoutStyle, forRoot id: UUID) -> BoardEdit? {
        guard let previous = layoutStyle(ofRoot: id), previous != style, var root = nodes[id] else { return nil }
        var config = root.branchLayout ?? BranchLayout(style: style)
        config.style = style
        root.branchLayout = config
        if style == .right {
            // Siblings that were adjacent in one column must stay together in a single-column outline.
            let ranges = boundaries.values.filter { $0.parentID == id && $0.members.count > 1 }.map(\.members)
            if !ranges.isEmpty { root.children = BranchLayout.groups(root.children, boundedBy: ranges).flatMap { $0 } }
        }
        return BoardEdit(nodes: [.init(id: id, node: root)])
    }

    public func mainBranchesSharingBoundaries(with selection: Set<UUID>, under root: UUID) -> Set<UUID> {
        guard !boundaries.isEmpty, let node = nodes[root] else { return selection }
        let ranges = boundaries.values.filter { $0.parentID == root && $0.members.count > 1 }.map(\.members)
        guard !ranges.isEmpty else { return selection }
        return Set(
            BranchLayout.groups(node.children, boundedBy: ranges).filter { !selection.isDisjoint(with: $0) }.joined())
    }

    public func movingMainBranches(_ selection: Set<UUID>, under root: UUID, to side: BranchSide, before next: UUID?)
        -> BoardEdit?
    {
        guard layoutStyle(ofRoot: root) == .bothSides, var node = nodes[root], var config = node.branchLayout,
            !selection.isEmpty, selection.allSatisfy({ parents[$0] == root })
        else { return nil }
        let moved = mainBranchesSharingBoundaries(with: selection, under: root)
        let ordered = node.children.filter(moved.contains)
        guard next.map({ !moved.contains($0) && config.sides[$0] == side }) ?? true else { return nil }
        for id in ordered { config.sides[id] = side }
        var children = node.children.filter { !moved.contains($0) }
        let index = next.flatMap { children.firstIndex(of: $0) } ?? children.endIndex
        children.insert(contentsOf: ordered, at: index)
        // Preserve the underlying outline order when only the visual side changes.
        if children.filter({ config.sides[$0] == side }) != node.children.filter({ config.sides[$0] == side }) {
            node.children = children
        }
        node.branchLayout = config
        guard nodes[root] != node else { return nil }
        return BoardEdit(nodes: [.init(id: root, node: node)])
    }

    /// An offscreen board can receive edits before a window has measured its cards.
    func branchSpan(_ id: UUID, measured: [UUID: CGFloat]) -> CGFloat {
        if let height = measured[id] { return height }
        var spans: [UUID: CGFloat] = [:]
        var pending = [(id, false)]
        while let (current, visited) = pending.popLast(), let node = nodes[current] {
            if let cached = measured[current] {
                spans[current] = cached
                continue
            }
            let own = node.content.kind.isResource ? MapMetrics.resourceHeight : MapMetrics.minimumNodeHeight
            if node.isCollapsed || node.children.isEmpty {
                spans[current] = own
                continue
            }
            if visited {
                let stack = node.children.reduce(-MapMetrics.verticalGap) {
                    $0 + (spans[$1] ?? 0) + MapMetrics.verticalGap
                }
                spans[current] = max(own, stack)
            } else {
                pending.append((current, true))
                pending.append(contentsOf: node.children.map { ($0, false) })
            }
        }
        return spans[id] ?? MapMetrics.minimumNodeHeight
    }
}

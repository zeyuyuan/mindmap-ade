import Foundation

public enum NodePriority: String, Codable, CaseIterable, Sendable {
    case p0 = "P0"
    case p1 = "P1"
    case p2 = "P2"
    case p3 = "P3"
}

public enum MarkerIcon: String, Codable, CaseIterable, Sendable {
    case idea, lightning, bookmark, star, milestone, tools, question, pin
}

public enum StandardTag: String, Codable, CaseIterable, Sendable {
    case verify, blocked, performance, bug, discussion, accessibility, regression

    public var names: (english: String, chinese: String) {
        switch self {
        case .verify: ("Needs verification", "待验证")
        case .blocked: ("Blocked", "阻塞")
        case .performance: ("Performance", "性能")
        case .bug: ("Bug", "缺陷")
        case .discussion: ("To discuss", "待讨论")
        case .accessibility: ("Accessibility review", "无障碍审查")
        case .regression: ("Regression", "回归")
        }
    }
}

public enum NodeTag: Codable, Hashable, Sendable {
    case standard(StandardTag)
    case custom(id: UUID, name: String)

    public static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping.lowercased()
    }

    public static func customName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.utf8.count <= 128,
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return name
    }

    public var key: String {
        switch self {
        case .standard(let tag): tag.rawValue
        case .custom(let id, _): id.uuidString.lowercased()
        }
    }

    public var name: String {
        switch self {
        case .standard(let tag): tag.names.english
        case .custom(_, let name): name
        }
    }

    public var aliases: [String] {
        switch self {
        case .standard(let tag):
            return [tag.rawValue, tag.names.english, tag.names.chinese] + (tag == .performance ? ["perf"] : [])
        case .custom(_, let name): return [name]
        }
    }

    public var isCustom: Bool { if case .custom = self { true } else { false } }
}

public enum NodeMarker: Hashable, Codable, Sendable {
    case priority(NodePriority)
    case tag(NodeTag)
    case icon(MarkerIcon)
}

public struct NodeMarkers: Hashable, Codable, Sendable {
    public var priority: NodePriority?
    public var tags: [NodeTag]
    public private(set) var icons: [MarkerIcon]

    public init(priority: NodePriority? = nil, tags: [NodeTag] = [], icons: [MarkerIcon] = []) {
        self.priority = priority
        self.tags = tags
        self.icons = []
        replaceIcons(with: icons)
    }

    public init(priority: NodePriority? = nil, tags: [NodeTag] = [], icon: MarkerIcon?) {
        self.init(priority: priority, tags: tags, icons: icon.map { [$0] } ?? [])
    }

    /// Single-icon clients read the first choice and replace the list on assignment.
    public var icon: MarkerIcon? {
        get { icons.first }
        set { icons = newValue.map { [$0] } ?? [] }
    }

    private enum CodingKeys: String, CodingKey { case priority, tags, icon, icons }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let priority = try values.decodeIfPresent(NodePriority.self, forKey: .priority)
        let tags = try values.decodeIfPresent([NodeTag].self, forKey: .tags) ?? []
        if let list = try values.decodeIfPresent([MarkerIcon].self, forKey: .icons) {
            self.init(priority: priority, tags: tags, icons: list)
        } else {
            self.init(priority: priority, tags: tags, icon: try values.decodeIfPresent(MarkerIcon.self, forKey: .icon))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(priority, forKey: .priority)
        try values.encode(tags, forKey: .tags)
        if icons.count > 1 {
            try values.encode(icons, forKey: .icons)
        } else {
            try values.encodeIfPresent(icons.first, forKey: .icon)
        }
    }

    public mutating func replaceIcons(with list: [MarkerIcon]) {
        var seen = Set<MarkerIcon>()
        icons = list.filter { seen.insert($0).inserted }
    }

    public var leadingCount: Int { icons.count + (priority == nil ? 0 : 1) }
    public var hasFooter: Bool { !tags.isEmpty }
    public var isEmpty: Bool { priority == nil && tags.isEmpty && icons.isEmpty }

    public func contains(_ marker: NodeMarker) -> Bool {
        switch marker {
        case .priority(let p): priority == p
        case .tag(let t): tags.contains(t)
        case .icon(let i): icons.contains(i)
        }
    }

    public mutating func set(_ marker: NodeMarker, enabled: Bool) {
        switch marker {
        case .priority(let p): if enabled { priority = p } else if priority == p { priority = nil }
        case .icon(let i):
            if enabled {
                if !icons.contains(i) { icons.append(i) }
            } else {
                icons.removeAll { $0 == i }
            }
        case .tag(let t):
            if enabled {
                if !tags.contains(t) { tags.append(t) }
            } else {
                tags.removeAll { $0 == t }
            }
        }
    }
}

extension MindMapBoard {
    public var availableTags: [NodeTag] { StandardTag.allCases.map(NodeTag.standard) + customTags }

    public func tag(named name: String, creating: Bool = false) -> NodeTag? {
        let key = NodeTag.normalized(name)
        guard !key.isEmpty else { return nil }
        if let existing = availableTags.first(where: { $0.aliases.contains { NodeTag.normalized($0) == key } }) {
            return existing
        }
        guard creating, let label = NodeTag.customName(name) else { return nil }
        return .custom(id: UUID(), name: label)
    }

    public func setting(_ marker: NodeMarker, enabled: Bool, on ids: Set<UUID>) -> BoardEdit? {
        var changes: [NodeReplacement] = []
        for id in ids {
            guard var node = nodes[id], node.content.kind.supportsMarkers else { return nil }
            if case .icon = marker, node.content.kind != .text { return nil }
            guard node.markers.contains(marker) != enabled else { continue }
            node.markers.set(marker, enabled: enabled)
            changes.append(NodeReplacement(id: id, node: node))
        }
        return changes.isEmpty ? nil : BoardEdit(nodes: changes)
    }
}

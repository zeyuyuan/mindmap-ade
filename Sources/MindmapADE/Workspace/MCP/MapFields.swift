import BlockDocuments
import Foundation
import MindMapCore

struct MapField {
    enum Name: String {
        case text, name, description, branch, task, progress

        var byteLimit: Int {
            switch self {
            case .branch: 255
            case .progress: 400
            default: 24_000
            }
        }
    }

    let name: Name
    let text: String
    let replace: ((String) -> MapNode)?

    var isEditable: Bool { replace != nil }
}

extension MapNode {
    func mapFields(isOrigin: Bool, hasRun: Bool) -> [MapField] {
        func field<T>(
            _ name: MapField.Name, _ value: T, at path: WritableKeyPath<T, String>,
            editable: Bool = true, content: @escaping (T) -> NodeContent
        ) -> MapField {
            let replacement: ((String) -> MapNode)? =
                editable
                ? { text in
                    var value = value
                    value[keyPath: path] = text
                    var node = self
                    node.content = content(value)
                    return node
                } : nil
            return MapField(name: name, text: value[keyPath: path], replace: replacement)
        }

        switch content {
        case .note:
            let markdown = editableDocument.markdown
            return [
                MapField(name: .text, text: markdown) { value in
                    value == markdown ? self : self.withDocument(BlockDocument(markdown: value))
                }
            ]
        case .text:
            return [
                MapField(name: .text, text: text) { text in
                    var node = self
                    node.text = text
                    return node
                }
            ]
        case .branch(let branch):
            return [field(.name, branch, at: \.name, content: NodeContent.branch)]
        case .project(let project):
            return [
                field(.name, project, at: \.name, content: NodeContent.project),
                field(.description, project, at: \.details, content: NodeContent.project),
            ]
        case .worktree(let worktree):
            guard worktree.location == nil, worktree.choice.mode != .existing else { return [] }
            return [
                field(
                    .branch, worktree, at: \.choice.branch, editable: worktree.choice.pendingPlan == nil,
                    content: NodeContent.worktree)
            ]
        case .agent(let agent):
            let task = field(
                .task, agent, at: \.task, editable: !agent.isConfigured && !hasRun, content: NodeContent.agent)
            let name = field(.name, agent, at: \.name, content: NodeContent.agent)
            let progress = MapField(name: .progress, text: agent.progress ?? "") { text in
                var agent = agent
                agent.progress = text
                var node = self
                node.content = .agent(agent)
                return node
            }
            return isOrigin ? [progress, task, name] : [task, name, progress]
        case .gitChanges:
            return []
        }
    }
}

extension MapNode {
    var mapMarkers: [String: Any]? {
        guard content.kind.supportsMarkers else { return nil }
        return [
            "priority": markers.priority?.rawValue as Any? ?? NSNull(),
            "icon": markers.icon?.rawValue as Any? ?? NSNull(),
            "icons": markers.icons.map(\.rawValue),
            "tags": markers.tags.map { t in
                if case .standard(let s) = t { return s.rawValue }
                return t.name
            },
        ]
    }

    mutating func patchMapMarkers(_ value: Any, in board: MindMapBoard) throws {
        guard content.kind.supportsMarkers else {
            throw WorkspaceIssue("Choose a map topic for tags, priority, or icons. Sticky notes accept Markdown text.")
        }
        guard let patch = value as? [String: Any], !patch.isEmpty,
            Set(patch.keys).isSubset(of: ["priority", "icons", "icon", "tags"])
        else { throw WorkspaceIssue("Provide a markers object containing priority, tags, or icons.") }
        var next = markers
        if let p = patch["priority"] {
            if p is NSNull {
                next.priority = nil
            } else if let text = p as? String, let priority = NodePriority(rawValue: text.uppercased()) {
                next.priority = priority
            } else {
                throw WorkspaceIssue("Priority must be P0, P1, P2, P3, or null.")
            }
        }
        if let i = patch["icon"] {
            if i is NSNull {
                next.icon = nil
            } else if content.kind == .text, let text = i as? String, let icon = MarkerIcon(rawValue: text) {
                next.icon = icon
            } else {
                throw WorkspaceIssue("Choose a supported icon for a text topic.")
            }
        }
        if let list = patch["icons"] {
            guard let names = list as? [String], names.isEmpty || content.kind == .text else {
                throw WorkspaceIssue("Provide an array of icons for a text topic.")
            }
            let icons = try names.map { name in
                guard let icon = MarkerIcon(rawValue: name) else { throw WorkspaceIssue("Unknown icon: \(name).") }
                return icon
            }
            if patch["icon"] != nil, next.icon != icons.first {
                throw WorkspaceIssue("When both fields are supplied, icon must match the first entry in icons.")
            }
            next.replaceIcons(with: icons)
        }
        if let t = patch["tags"] {
            guard let names = t as? [String], names.count <= 128 else {
                throw WorkspaceIssue("Provide an array of up to 128 tag names.")
            }
            var seen = Set<String>()
            var list: [NodeTag] = []
            for name in names where seen.insert(NodeTag.normalized(name)).inserted {
                guard let tag = board.tag(named: name, creating: true) else {
                    throw WorkspaceIssue("Provide a nonempty tag name of up to 128 UTF-8 bytes.")
                }
                if !list.contains(tag) { list.append(tag) }
            }
            next.tags = list
        }
        markers = next
    }
}

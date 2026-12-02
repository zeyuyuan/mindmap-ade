import AppKit
import QuartzCore
import Testing

@testable import MindMapCore
@testable import MindmapADE

@MainActor
struct RendererRegressionTests {
    private func connectors(in host: CALayer) -> [CAShapeLayer] {
        host.sublayers?.first?.sublayers?.flatMap { tree in
            (tree.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
        } ?? []
    }

    private func segmentCount(in layers: [CAShapeLayer]) -> Int {
        var count = 0
        for layer in layers {
            layer.path?.applyWithBlock { element in
                if element.pointee.type == .moveToPoint { count += 1 }
            }
        }
        return count
    }

    @Test(arguments: TreeLayoutStyle.allCases)
    func wideBranchesBatchEveryConnectorAndReusePathsWhilePanning(style: TreeLayoutStyle) throws {
        _ = NSApplication.shared
        let ids = (0..<10_000).map { _ in UUID() }
        var board = MindMapBoard(root: MapNode(id: ids[0]))
        board.apply(
            BoardEdit(
                nodes: ids.enumerated().map { index, id in
                    NodeReplacement(
                        id: id,
                        node: MapNode(id: id, text: "Topic", children: index == 0 ? Array(ids.dropFirst()) : []))
                }))
        if let edit = board.settingLayout(style, forRoot: ids[0]) { board.apply(edit) }
        let layout = TreeLayout.make(board: board, sizes: [:])
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        let viewport = CGRect(x: 0, y: 0, width: 1000, height: 640)
        let start = ContinuousClock.now
        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: viewport, selection: [], backingScale: 2)
        let elapsed = start.duration(to: .now)
        let original = connectors(in: host)
        #expect(original.count == 40)
        #expect(segmentCount(in: original) == 9_999)
        let paths = try original.map { (ObjectIdentifier($0), try #require($0.path)) }
        renderer.render(
            board: board, layout: layout, camera: MapCamera(translation: CGPoint(x: 1, y: 1)),
            viewport: viewport, selection: [], backingScale: 2)
        let panned = Dictionary(uniqueKeysWithValues: connectors(in: host).map { (ObjectIdentifier($0), $0) })
        for (id, path) in paths {
            #expect(panned[id]?.path === path)
        }
        board.apply(try #require(board.togglingCollapse(ids[0])))
        renderer.render(
            board: board, layout: TreeLayout.make(board: board, sizes: [:]), camera: MapCamera(),
            viewport: viewport, selection: [], backingScale: 2)
        #expect(connectors(in: host).isEmpty)
        print(
            "10,000-node \(style) layout: \(original.count) connector layers, 9,999 curves; initial layer update \(elapsed)"
        )
    }

    @Test func aConnectorCrossingTheViewportSurvivesWhenBothTopicsAreCulled() throws {
        let parent = MapNode(text: "Parent")
        var board = MindMapBoard(root: parent)
        let child = try #require(board.inserting(text: "Child", parent: parent.id))
        board.apply(child.edit)
        let parentFrame = CGRect(x: 0, y: 0, width: 96, height: 36)
        let childFrame = CGRect(x: 1000, y: 1000, width: 96, height: 36)
        let bounds = parentFrame.union(childFrame)
        let layout = MapLayout(
            nodes: [
                parent.id: PlacedNode(
                    id: parent.id, rootID: parent.id, frame: parentFrame, subtreeBounds: bounds,
                    depth: 0, children: [child.id], descendantCount: 1),
                child.id: PlacedNode(
                    id: child.id, rootID: parent.id, frame: childFrame, subtreeBounds: childFrame,
                    depth: 1, children: [], descendantCount: 0),
            ], orderedIDs: [parent.id, child.id], roots: board.roots, bounds: bounds)
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        let camera = MapCamera(translation: CGPoint(x: -450, y: -450))
        #expect(layout.visibleNodes(in: camera.worldRect(viewport)).isEmpty)
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        renderer.render(
            board: board, layout: layout, camera: camera, viewport: viewport, selection: [], backingScale: 2)
        #expect(segmentCount(in: connectors(in: host)) == 1)
    }

    @Test func resourceIconsAreCachedAndHideWhenTheTopicLayerIsReusedForText() throws {
        _ = NSApplication.shared
        let project = MapNode(content: .project(ProjectTopic()))
        var board = MindMapBoard(root: project)
        let note = try #require(board.inserting(text: "Plain note", parent: nil, position: CGPoint(x: 2000, y: 0)))
        board.apply(note.edit)
        let layout = TreeLayout.make(
            board: board,
            sizes: [project.id: CGSize(width: MapMetrics.resourceMinimumWidth, height: MapMetrics.resourceHeight)])
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        let viewport = CGRect(x: 0, y: 0, width: 300, height: 200)
        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: viewport, selection: [], backingScale: 2)
        let trees = try #require(host.sublayers?.first?.sublayers)
        let topic = try #require(trees.first?.sublayers?.first)
        let icon = try #require(topic.sublayers?.first { $0.contents != nil })
        let image = try #require(icon.contents as AnyObject?)
        #expect(!icon.isHidden)
        renderer.render(
            board: board, layout: layout, camera: MapCamera(translation: CGPoint(x: 1, y: 0)),
            viewport: viewport, selection: [], backingScale: 2)
        #expect(icon.contents as AnyObject? === image)
        renderer.render(
            board: board, layout: layout, camera: MapCamera(translation: CGPoint(x: -2000, y: 0)),
            viewport: viewport, selection: [], backingScale: 2)
        #expect(trees.last?.sublayers?.first === topic)
        #expect(icon.isHidden)
    }

    @Test func activeTerminalHighlightMovesAndClearsIndependentlyOfSelection() throws {
        _ = NSApplication.shared
        let first = MapNode(content: .agent(AgentTopic(task: "First session")))
        let second = MapNode(content: .agent(AgentTopic(task: "Second session")))
        var board = MindMapBoard(root: first)
        board.apply(
            try #require(board.inserting(second, parent: nil, position: CGPoint(x: 0, y: 100))).edit)
        let size = CGSize(width: MapMetrics.resourceMinimumWidth, height: MapMetrics.resourceHeight)
        let layout = TreeLayout.make(board: board, sizes: [first.id: size, second.id: size])
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        let viewport = CGRect(x: 0, y: 0, width: 300, height: 200)

        func render(activePaneNodeID: UUID?, agentEditedTopics: [UUID: ContinuousClock.Instant] = [:]) {
            renderer.render(
                board: board, layout: layout, camera: MapCamera(), viewport: viewport,
                selection: [second.id], backingScale: 2, activePaneNodeID: activePaneNodeID,
                agentEditedTopics: agentEditedTopics)
        }

        render(activePaneNodeID: nil)
        let trees = try #require(host.sublayers?.first?.sublayers)
        let firstCard = try #require(trees.first?.sublayers?.first)
        let secondCard = try #require(trees.last?.sublayers?.first)
        let firstIcon = try #require(firstCard.sublayers?.first { $0.contents != nil })
        let secondIcon = try #require(secondCard.sublayers?.first { $0.contents != nil })
        let background = try #require(firstCard.backgroundColor)
        let icon = try #require(firstIcon.contents as AnyObject?)

        render(activePaneNodeID: first.id)
        #expect(firstCard.backgroundColor != background)
        #expect(firstIcon.contents as AnyObject? !== icon)
        #expect(firstCard.borderWidth == CanvasStyle.borderWidth)
        #expect(secondCard.backgroundColor == background)
        #expect(secondCard.borderWidth == CanvasStyle.selectedBorderWidth)

        render(activePaneNodeID: second.id)
        #expect(firstCard.backgroundColor == background)
        #expect(firstIcon.contents as AnyObject? === icon)
        #expect(secondCard.backgroundColor != background)
        #expect(secondIcon.contents as AnyObject? !== icon)
        #expect(secondCard.borderWidth == CanvasStyle.selectedBorderWidth)

        let activeBackground = secondCard.backgroundColor
        let activeIcon = secondIcon.contents as AnyObject?
        let selectionBorder = secondCard.borderColor
        let contentsCount = secondCard.sublayers?.count
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        render(activePaneNodeID: second.id, agentEditedTopics: [second.id: deadline])
        let key = try #require(secondCard.animationKeys()?.first)
        let fade = try #require(secondCard.animation(forKey: key) as? CABasicAnimation)
        #expect(secondCard.sublayers?.count == contentsCount)
        #expect((fade.fromValue as! CGColor) != activeBackground)
        #expect((fade.toValue as! CGColor) == activeBackground)
        #expect(fade.duration == 2)
        let remainingHold = fade.beginTime - secondCard.convertTime(CACurrentMediaTime(), from: nil)
        #expect((5.8...6).contains(remainingHold))
        #expect(secondCard.backgroundColor == activeBackground)
        #expect(secondCard.borderColor == selectionBorder)
        #expect(secondIcon.contents as AnyObject? === activeIcon)

        render(activePaneNodeID: second.id, agentEditedTopics: [second.id: deadline])
        #expect(secondCard.animation(forKey: key)?.beginTime == fade.beginTime)
        render(activePaneNodeID: second.id, agentEditedTopics: [second.id: deadline.advanced(by: .seconds(1))])
        #expect((secondCard.animation(forKey: key)?.beginTime ?? 0) > fade.beginTime + 0.8)

        render(activePaneNodeID: first.id, agentEditedTopics: [second.id: .now.advanced(by: .seconds(1))])
        let inProgress = try #require(secondCard.animation(forKey: key) as? CABasicAnimation)
        #expect(inProgress.beginTime < secondCard.convertTime(CACurrentMediaTime(), from: nil))
        #expect((inProgress.toValue as! CGColor) == background)

        render(activePaneNodeID: nil)
        #expect(secondCard.animation(forKey: key) == nil)
        #expect(secondCard.backgroundColor == background)
        #expect(secondIcon.contents as AnyObject? === icon)
        #expect(secondCard.borderWidth == CanvasStyle.selectedBorderWidth)
    }

    @Test func activeGitChangesCardHighlightsIndependentlyOfSelection() throws {
        _ = NSApplication.shared
        let location = WorktreeLocation(
            directory: "/checkout", gitCommonDirectory: "/project/.git", branch: "feature/git", commit: "abc",
            isPrimary: false)
        let worktree = MapNode(content: .worktree(WorktreeTopic(location: location)))
        var board = MindMapBoard(root: worktree)
        let changes = MapNode(content: .gitChanges(GitChangesTopic()))
        board.apply(try #require(board.inserting(changes, parent: worktree.id)).edit)
        let size = CGSize(width: MapMetrics.resourceMinimumWidth, height: MapMetrics.resourceHeight)
        let layout = TreeLayout.make(board: board, sizes: [worktree.id: size, changes.id: size])
        let host = CALayer()
        let renderer = MapRenderer(layer: host)
        let viewport = CGRect(x: 0, y: 0, width: 640, height: 200)

        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: viewport,
            selection: [worktree.id], backingScale: 2, activePaneNodeID: nil)
        let tree = try #require(host.sublayers?.first?.sublayers?.first)
        let cards = try #require(tree.sublayers?.filter { $0.cornerRadius == CanvasStyle.nodeRadius })
        let changesCard = try #require(cards.first { $0.frame == layout.nodes[changes.id]?.frame })
        let changesIcon = try #require(changesCard.sublayers?.first { $0.contents != nil })
        let idleBackground = try #require(changesCard.backgroundColor)
        let idleIcon = try #require(changesIcon.contents as AnyObject?)

        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: viewport,
            selection: [worktree.id], backingScale: 2, activePaneNodeID: changes.id)
        #expect(changesCard.backgroundColor != idleBackground)
        #expect(changesIcon.contents as AnyObject? !== idleIcon)

        renderer.render(
            board: board, layout: layout, camera: MapCamera(), viewport: viewport,
            selection: [worktree.id], backingScale: 2, activePaneNodeID: nil)
        #expect(changesCard.backgroundColor == idleBackground)
        #expect(changesIcon.contents as AnyObject? === idleIcon)
    }

    @Test func progressiveDisclosureShowsExpandedMinusOnlyOnHoverOrSelectionAndHighlightsAncestorPath() throws {
        _ = NSApplication.shared
        let root = MapNode(text: "Mindmap ADE Visual Upgrade")
        var board = MindMapBoard(root: root)
        let design = try #require(board.inserting(text: "Canvas & Surfaces", parent: root.id))
        board.apply(design.edit)
        let leafA = try #require(board.inserting(text: "Soft card elevation & hierarchy", parent: design.id))
        board.apply(leafA.edit)
        let leafB = try #require(board.inserting(text: "Continuous squircle corners", parent: design.id))
        board.apply(leafB.edit)

        var projectTopic = ProjectTopic()
        projectTopic.name = "mindmap-ade"
        projectTopic.directory = "/Users/dev/mindmap-ade"
        projectTopic.location = ProjectLocation(
            directory: "/Users/dev/mindmap-ade", gitCommonDirectory: "/Users/dev/mindmap-ade/.git")
        let project = try #require(board.inserting(MapNode(content: .project(projectTopic)), parent: root.id))
        board.apply(project.edit)

        let wtLocation = WorktreeLocation(
            directory: "/Users/dev/worktrees/ui-improve", gitCommonDirectory: "/Users/dev/mindmap-ade/.git",
            branch: "feat/ui-polish", commit: "abc1234", isPrimary: false)
        let worktree = try #require(
            board.inserting(MapNode(content: .worktree(WorktreeTopic(location: wtLocation))), parent: project.id))
        board.apply(worktree.edit)

        let changes = try #require(
            board.inserting(MapNode(content: .gitChanges(GitChangesTopic())), parent: worktree.id))
        board.apply(changes.edit)

        var activeAgentTopic = AgentTopic(task: "Refine canvas cards & floating glass chrome", cli: .codex)
        activeAgentTopic.name = "UI Polish Agent"
        activeAgentTopic.isConfigured = true
        let activeAgent = try #require(
            board.inserting(MapNode(content: .agent(activeAgentTopic)), parent: worktree.id))
        board.apply(activeAgent.edit)

        let foldedBranch = try #require(board.inserting(text: "Backlog & Experiments", parent: root.id))
        board.apply(foldedBranch.edit)
        var hiddenAgentTopic = AgentTopic(task: "Explore themes")
        hiddenAgentTopic.name = "Theme Explorer"
        hiddenAgentTopic.isConfigured = true
        let hiddenAgent = try #require(
            board.inserting(MapNode(content: .agent(hiddenAgentTopic)), parent: foldedBranch.id))
        board.apply(hiddenAgent.edit)
        let hiddenNote = try #require(board.inserting(text: "Typography notes", parent: foldedBranch.id))
        board.apply(hiddenNote.edit)
        board.apply(try #require(board.togglingCollapse(foldedBranch.id)))

        var measurements = TopicMeasurements()
        let layout = measurements.layout(
            board: board, regularFont: CanvasStyle.font(root: false).fontName,
            branchFont: CanvasStyle.font(depth: 1).fontName,
            rootFont: CanvasStyle.font(root: true).fontName,
            resourceFont: CanvasStyle.resourceTitleFont.fontName,
            checkCancellation: {})

        let host = CALayer()
        let viewport = CGRect(x: 0, y: 0, width: 1120, height: 640)
        host.frame = viewport
        host.isGeometryFlipped = true
        let renderer = MapRenderer(layer: host)
        var camera = MapCamera()
        camera.fit(layout.bounds, in: viewport, padding: 56, maximumZoom: 1)

        let runStates: [UUID: AgentRun.State] = [
            activeAgent.id: .running,
            hiddenAgent.id: .running,
        ]
        let runtimeDetails: [UUID: String] = [
            project.id: "main",
            changes.id: "4 files · +186 -42",
            activeAgent.id: "Running · Codex",
        ]
        let summaries = AgentBranchSummary.make(states: runStates, in: board, expandedAncestors: [])

        // Unselected & unhovered expanded node hides its disclosure control; collapsed node keeps its badge visible.
        renderer.render(
            board: board, layout: layout, camera: camera, viewport: viewport,
            selection: [], backingScale: 2, runtimeDetails: runtimeDetails,
            agentSummaries: summaries, hoveredNodeID: nil, agentRunStates: runStates)
        let tree = try #require(host.sublayers?.first?.sublayers?.first)
        let rootOrigin = try #require(layout.roots.first?.position)
        func cardLayer(for id: UUID) throws -> CALayer {
            let expected = try #require(layout.nodes[id]?.frame).offsetBy(dx: -rootOrigin.x, dy: -rootOrigin.y)
            return try #require(tree.sublayers?.first { !($0 is CAShapeLayer) && $0.frame == expected })
        }
        let designCard = try cardLayer(for: design.id)
        let foldedCard = try cardLayer(for: foldedBranch.id)
        let designDisclosure = try #require(designCard.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        let foldedDisclosure = try #require(foldedCard.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        #expect(designDisclosure.isHidden)
        #expect(!foldedDisclosure.isHidden)

        // Hovering an expanded node reveals its collapse minus control.
        renderer.render(
            board: board, layout: layout, camera: camera, viewport: viewport,
            selection: [], backingScale: 2, runtimeDetails: runtimeDetails,
            agentSummaries: summaries, hoveredNodeID: design.id, agentRunStates: runStates)
        #expect(!designDisclosure.isHidden)

        // Selecting a deep node highlights its ancestor lineage edges.
        renderer.render(
            board: board, layout: layout, camera: camera, viewport: viewport,
            selection: [activeAgent.id], backingScale: 2, runtimeDetails: runtimeDetails,
            activePaneNodeID: activeAgent.id, agentSummaries: summaries,
            hoveredNodeID: design.id, agentRunStates: runStates)
        let highlightedColor = CanvasStyle.highlightedEdgeColor.cgColor
        let highlightedBatches = connectors(in: host).filter { $0.strokeColor == highlightedColor }
        #expect(segmentCount(in: highlightedBatches) == 3)
    }
}

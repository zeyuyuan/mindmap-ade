import AppKit
import MindMapCore
import SwiftUI

struct MindMapCanvas: NSViewRepresentable {
    let session: BoardSession
    let workspace: WorkspaceStore
    let actions: EditorActions
    let revision: Int
    let runtimeDetails: [UUID: String]
    let activePaneNodeID: UUID?
    let agentEditedTopics: [UUID: ContinuousClock.Instant]
    let agentRunStates: [UUID: AgentRun.State]

    func makeNSView(context: Context) -> MindMapCanvasView {
        MindMapCanvasView(session: session, workspace: workspace, actions: actions)
    }

    func updateNSView(_ view: MindMapCanvasView, context: Context) {
        view.update(session: session, revision: revision)
        view.updatePresentation(
            runtimeDetails: runtimeDetails, activePaneNodeID: activePaneNodeID, agentEditedTopics: agentEditedTopics,
            agentRunStates: agentRunStates)
    }

    static func dismantleNSView(_ view: MindMapCanvasView, coordinator: ()) {
        view.prepareForRemoval()
    }
}

/// A separate native host keeps future terminal surfaces independent of lightweight drawing layers.
final class NativeNodeHostView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private final class TopicEditorBackdrop: NSView {
    var acceptsInput = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        acceptsInput ? super.hitTest(point) : nil
    }
}

final class MindMapCanvasView: NSView, NSTextViewDelegate, NSTextFieldDelegate, NSUserInterfaceValidations,
    NSPopoverDelegate
{
    private static let branchPasteboardType = NSPasteboard.PasteboardType("com.zeyuyuan.mindmap-ade.branches.v1")
    private static let worktreeNameHint = "Tab uses default · Click away to create"
    private static let singleSelectionHint = "Select one topic for this action."

    private(set) var session: BoardSession
    private weak var workspace: WorkspaceStore?
    private weak var actions: EditorActions?
    private let layoutService = TextLayoutService()
    private var layoutTask: Task<Void, Never>?
    private var appliedRevision = -1
    private var presentation: LayoutPresentation?
    private var savedLayout: (request: LayoutRequest, layout: MapLayout)?
    private var requestedLayout: LayoutRequest?
    private var expandedAncestors = Set<UUID>()
    private var jumpAfterLayout: UUID?
    private var branchFocus: BranchFocus?
    private var pendingFit = false
    private var mapLayout: MapLayout { presentation?.layout ?? .empty }
    private var renderer: MapRenderer!
    private let nativeHost = NativeNodeHostView()
    private var camera = MapCamera()
    private var hasCamera = false
    private(set) var selected = Set<UUID>()
    private var hoveredNodeID: UUID?
    private var hoveredDisclosureID: UUID?
    private var edit: InlineEdit?
    private var editingID: UUID? { edit?.id }
    private var editor: TopicTextView? { edit?.topic?.view }
    private var worktreeNameField: NSTextField? { edit?.worktreeField }
    private var pendingWorktreeCreations = Set<NodeAddress>()
    private var editingTextView: NSTextView? {
        editor ?? (worktreeNameField?.currentEditor() as? NSTextView)
    }
    private var nodePopover: NSPopover?
    private weak var nodeFormModel: NodeFormModel?
    private var formAddress: NodeAddress?
    private var formLease: UUID?
    private var configureAfterLayout: UUID?
    private var runtimeDetails: [UUID: String] = [:]
    private var activePaneNodeID: UUID?
    private var agentEditedTopics: [UUID: ContinuousClock.Instant] = [:]
    private var agentRunStates: [UUID: AgentRun.State] = [:]
    private var agentSummaries: [UUID: AgentBranchSummary] = [:]
    private var agentSummaryReach: CGFloat = 0
    private var committedEditors: [UUID: CommittedEditor] = [:]
    private var revealAfterLayout: UUID?
    private var revealAfterTerminalResize: UUID?
    private var finishingEdit = false
    private var contextPoint = CGPoint.zero
    private var tracking: NSTrackingArea?
    private var isSpaceDown = false
    private var pointerGesture: PointerGesture?
    private var dragPanTask: Task<Void, Never>?
    private var accessibilityNodes: [UUID: TopicAccessibilityElement] = [:]
    private var accessibilityDisclosures: [UUID: TopicDisclosureAccessibilityElement] = [:]
    private var accessibilityAgentSummaries: [UUID: TopicAgentSummaryAccessibilityElement] = [:]
    private var accessibilityOrder: [UUID] = []
    private var accessibilityRevision = -1
    private var accessibilitySelection = Set<UUID>()

    private struct LayoutRequest: Equatable {
        let revision: Int
        let expandedAncestors: Set<UUID>
        let draft: DraftGeometry?

        func isAnotherFrameOfSameEdit(as other: Self) -> Bool {
            revision == other.revision && expandedAncestors == other.expandedAncestors
                && draft != nil && draft?.editID == other.draft?.editID
        }
    }

    private struct DraftGeometry: Equatable {
        let id: UUID
        let editID: UUID
        let size: CGSize
    }

    private struct InlineEdit {
        enum Input {
            case topic(TopicEditor)
            case worktree(NSTextField)
        }

        let id: UUID
        let token: UUID?
        let generation = UUID()
        let originalText: String
        let input: Input
        var draft: DraftGeometry?

        var topic: TopicEditor? {
            if case .topic(let editor) = input { return editor }
            return nil
        }

        var worktreeField: NSTextField? {
            if case .worktree(let field) = input { return field }
            return nil
        }
    }

    private final class TopicEditor {
        let view: TopicTextView
        let scroll: NSScrollView
        let backdrop: TopicEditorBackdrop
        let provisionalFrame: CGRect
        var draftSize: CGSize

        init(view: TopicTextView, scroll: NSScrollView, backdrop: TopicEditorBackdrop, frame: CGRect) {
            self.view = view
            self.scroll = scroll
            self.backdrop = backdrop
            provisionalFrame = frame
            draftSize = frame.size
        }
    }

    private struct LayoutPresentation {
        let request: LayoutRequest
        var board: MindMapBoard
        let layout: MapLayout
    }

    private struct CommittedEditor {
        let backdrop: TopicEditorBackdrop
        let worldFrame: CGRect
        let bounds: CGRect
        let text: String
    }

    private struct BranchFocus {
        let root: UUID
        let previousCamera: MapCamera
        var topics: Set<UUID>
    }

    private var layoutRequest: LayoutRequest {
        LayoutRequest(revision: session.layoutRevision, expandedAncestors: expandedAncestors, draft: edit?.draft)
    }

    private var renderedLayout: LayoutRequest? { presentation?.request }

    private var displayedBoard: MindMapBoard {
        // Camera and selection redraws can run while a new layout is being measured.
        if let presentation, presentation.request.revision != session.layoutRevision { return presentation.board }
        return session.board
    }

    private enum EditingCompletion {
        case blur, submit, keepDraft, cancel
    }

    private struct PointerGesture {
        enum Mode {
            case pan
            case marquee(Set<UUID>)
            case branches
        }

        enum Phase {
            case pressed(node: UUID?, selectsOnRelease: Bool, mode: Mode)
            case panning
            case marquee(Set<UUID>)
            case dragging(BranchDrag)
            case ignored
        }

        let start: CGPoint
        let worldStart: CGPoint
        var last: CGPoint
        var phase: Phase

        var branch: BranchDrag? {
            if case .dragging(let drag) = phase { return drag }
            return nil
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(session: BoardSession, workspace: WorkspaceStore, actions: EditorActions) {
        self.session = session
        self.workspace = workspace
        self.actions = actions
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = CanvasStyle.canvasBackgroundColor.cgColor
        renderer = MapRenderer(layer: layer!)
        addSubview(nativeHost)
        if let saved = workspace.cameras[session.id] {
            camera = saved
            hasCamera = true
        }
        selected = workspace.selections[session.id] ?? Set(session.board.roots.prefix(1).map(\.id))
        actions.canvas = self
        setAccessibilityRole(.group)
        setAccessibilityLabel("Mind map canvas")
        setAccessibilityHelp(
            "Shift-drag from blank canvas to select topics. Use Tab to add a child, Return to add a sibling, "
                + "and arrow keys to navigate topics.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(session: BoardSession, revision: Int, refreshingLayout: Bool = false) {
        if self.session !== session {
            if pointerGesture != nil { resetPointerGesture() }
            closeNodeForm()
            configureAfterLayout = nil
            revealAfterTerminalResize = nil
            revealAfterLayout = nil
            jumpAfterLayout = nil
            finishEditing(restoringFocus: false)
            clearCommittedEditors()
            persistCamera()
            self.session = session
            actions?.hint = EditorActions.defaultHint
            branchFocus = nil
            expandedAncestors.removeAll()
            appliedRevision = -1
            presentation = nil
            savedLayout = nil
            requestedLayout = nil
            pendingFit = false
            activePaneNodeID = nil
            agentEditedTopics.removeAll()
            agentRunStates.removeAll()
            refreshAgentSummaries()
            camera = workspace?.cameras[session.id] ?? MapCamera()
            hasCamera = workspace?.cameras[session.id] != nil
            selected = workspace?.selections[session.id] ?? Set(session.board.roots.prefix(1).map(\.id))
            hoveredNodeID = nil
            hoveredDisclosureID = nil
            accessibilityNodes.removeAll()
            accessibilityDisclosures.removeAll()
            accessibilityAgentSummaries.removeAll()
            render()
        }
        actions?.canvas = self
        if let address = formAddress, session.board.nodes[address.nodeID] == nil { closeNodeForm() }
        if worktreeNameField != nil, let editingID, session.board.nodes[editingID]?.worktreeCreationDraft == nil {
            finishEditing(.cancel)
        }
        guard appliedRevision != revision || refreshingLayout else { return }
        appliedRevision = revision
        if renderedLayout?.revision != session.layoutRevision {
            expandedAncestors = expandedAncestors.filter { session.board.nodes[$0]?.isCollapsed == true }
        }
        requestLayout()
        if renderedLayout == layoutRequest || refreshingLayout {
            render()
            updateActions()
        }
    }

    private func requestLayout() {
        let request = layoutRequest
        if renderedLayout == request {
            if requestedLayout != nil {
                layoutTask?.cancel()
                requestedLayout = nil
            }
            return
        }
        guard requestedLayout != request else { return }
        if let requestedLayout, requestedLayout.isAnotherFrameOfSameEdit(as: request) { return }
        requestedLayout = request
        layoutTask?.cancel()
        let session = self.session
        let board = session.board
        let regular = CanvasStyle.font(root: false).fontName
        let branch = CanvasStyle.font(depth: 1).fontName
        let root = CanvasStyle.font(root: true).fontName
        let resource = CanvasStyle.resourceTitleFont.fontName
        let baseline =
            savedLayout?.request.revision == request.revision
                && savedLayout?.request.expandedAncestors == request.expandedAncestors
            ? savedLayout?.layout : nil
        layoutTask = Task { [weak self, layoutService] in
            do {
                let result = try await layoutService.layout(
                    board: board, regularFont: regular, branchFont: branch, rootFont: root, resourceFont: resource,
                    expandedAncestors: request.expandedAncestors,
                    draft: request.draft.map { ($0.id, $0.size, baseline) })
                guard let self, !Task.isCancelled, self.session === session else { return }
                self.requestedLayout = nil
                let latest = self.layoutRequest
                guard latest == request || latest.isAnotherFrameOfSameEdit(as: request) else { return }
                let topologyChanged =
                    self.renderedLayout?.revision != request.revision
                    || self.renderedLayout?.expandedAncestors != request.expandedAncestors
                self.presentation = LayoutPresentation(request: request, board: session.board, layout: result)
                if request.draft == nil { self.savedLayout = (request, result) }
                if topologyChanged { self.refreshAgentSummaries() }
                if !self.selected.isEmpty {
                    self.selected.formIntersection(result.nodes.keys)
                    if self.selected.isEmpty, let first = self.session.board.roots.first {
                        self.selected = [first.id]
                    }
                }
                self.initializeCameraIfNeeded()
                if topologyChanged, let root = self.branchFocus?.root {
                    if board.nodes[root] != nil {
                        self.branchFocus?.topics = board.descendants(of: root)
                    } else {
                        self.endBranchFocus()
                    }
                }
                if let id = self.jumpAfterLayout, let frame = result.nodes[id]?.frame {
                    self.centerTopic(frame)
                } else {
                    self.positionEditor()
                    self.render()
                }
                self.jumpAfterLayout = nil
                let worktreeBeingEdited = self.worktreeNameField == nil ? nil : self.editingID
                if let id = worktreeBeingEdited ?? self.revealAfterLayout, let frame = result.nodes[id]?.frame {
                    self.reveal(frame)
                }
                self.revealAfterLayout = nil
                if let id = self.configureAfterLayout {
                    self.configureAfterLayout = nil
                    self.configureNode(id)
                }
                self.updateActions()
                if self.pendingFit {
                    self.pendingFit = false
                    self.fitContent()
                }
                if self.layoutRequest != request { self.requestLayout() }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.session === session else { return }
                self.requestedLayout = nil
                self.actions?.hint = "The map could not be laid out."
            }
        }
    }

    func prepareForRemoval() {
        if pointerGesture != nil { resetPointerGesture() }
        closeNodeForm()
        finishEditing(.keepDraft)
        clearCommittedEditors()
        persistCamera()
        layoutTask?.cancel()
        if actions?.canvas === self { actions?.canvas = nil }
    }

    override func layout() {
        super.layout()
        nativeHost.frame = bounds
        initializeCameraIfNeeded()
        if let id = revealAfterTerminalResize, let frame = mapLayout.nodes[id]?.frame {
            revealAfterTerminalResize = nil
            reveal(frame)
        }
        render()
        positionEditor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = CanvasStyle.canvasBackgroundColor.cgColor
            if let topic = edit?.topic {
                topic.view.backgroundColor = CanvasStyle.cardBackgroundColor
                topic.backdrop.layer?.backgroundColor = CanvasStyle.cardBackgroundColor.cgColor
                topic.backdrop.layer?.borderColor = NSColor.controlAccentColor.cgColor
            }
            render()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        render()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self
        )
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    private func initializeCameraIfNeeded() {
        guard !hasCamera, bounds.width > 0, let root = mapLayout.roots.first,
            let frame = mapLayout.nodes[root.id]?.frame
        else { return }
        camera.translation = CGPoint(x: bounds.midX - frame.midX, y: bounds.midY - frame.midY)
        hasCamera = true
    }

    private func render() {
        guard renderer != nil else { return }
        if renderedLayout?.revision == session.layoutRevision { presentation?.board = session.board }
        positionCommittedEditors()
        let retiringEditors =
            !committedEditors.isEmpty && renderedLayout?.revision == session.layoutRevision ? committedEditors : [:]
        if !retiringEditors.isEmpty { committedEditors.removeAll() }
        var editingTitleIDs = Set(committedEditors.keys)
        if let editingID { editingTitleIDs.insert(editingID) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let backingScale = window?.backingScaleFactor ?? 2
            renderer.render(
                board: displayedBoard, layout: mapLayout, camera: camera, viewport: bounds,
                selection: selected, backingScale: backingScale,
                drag: pointerGesture?.branch?.preview,
                runtimeDetails: runtimeDetails, editingTitleIDs: editingTitleIDs,
                activePaneNodeID: activePaneNodeID, agentEditedTopics: agentEditedTopics,
                focusedTopics: branchFocus?.topics, agentSummaries: agentSummaries,
                hoveredNodeID: hoveredNodeID, hoveredDisclosureID: hoveredDisclosureID,
                agentRunStates: agentRunStates
            )
            renderer.showDropTarget(dropIndicator)
            for (id, preview) in retiringEditors {
                renderer.displayTitleIfNeeded(for: id)
                preview.backdrop.removeFromSuperview()
            }
        }
        updateAccessibility()
    }

    func updatePresentation(
        runtimeDetails: [UUID: String], activePaneNodeID: UUID?,
        agentEditedTopics: [UUID: ContinuousClock.Instant] = [:],
        agentRunStates: [UUID: AgentRun.State] = [:]
    ) {
        guard
            self.runtimeDetails != runtimeDetails || self.activePaneNodeID != activePaneNodeID
                || self.agentEditedTopics != agentEditedTopics || self.agentRunStates != agentRunStates
        else { return }
        self.runtimeDetails = runtimeDetails
        self.activePaneNodeID = activePaneNodeID
        self.agentEditedTopics = agentEditedTopics
        if self.agentRunStates != agentRunStates {
            self.agentRunStates = agentRunStates
            refreshAgentSummaries()
        }
        accessibilityRevision = -1
        render()
        updateActions()
    }

    private func refreshAgentSummaries() {
        agentSummaries = AgentBranchSummary.make(
            states: agentRunStates, in: displayedBoard, expandedAncestors: renderedLayout?.expandedAncestors ?? [])
        agentSummaryReach = agentSummaries.values.map(\.width).max() ?? 0
        accessibilityRevision = -1
    }

    private var canAddProject: Bool {
        guard !session.isReadOnly, selected.count <= 1 else { return false }
        guard let id = selected.first else { return true }
        return session.board.nodes[id]?.content.kind == .text && session.board.canInsertResource(.project, under: id)
    }

    private var selectedWorktreeParent: UUID? {
        guard !session.isReadOnly, selected.count == 1, let id = selected.first,
            let kind = session.board.nodes[id]?.content.kind, kind != .agent, kind != .gitChanges
        else { return nil }
        let parent = session.board.context(startingAt: id).worktreeID ?? id
        return session.board.canInsertResource(.worktree, under: parent) ? parent : nil
    }

    private var canAddWorktree: Bool { selectedWorktreeParent != nil }

    private var canLinkWorktree: Bool {
        guard !session.isReadOnly, selected.count == 1, let id = selected.first,
            let kind = session.board.nodes[id]?.content.kind, kind != .agent, kind != .gitChanges
        else { return false }
        return session.board.context(startingAt: id).worktreeID == nil
            && session.board.canInsertResource(.worktree, under: id)
    }

    private var selectedConfiguredWorktree: (id: UUID, topic: WorktreeTopic)? {
        guard !session.isReadOnly, selected.count == 1, let id = selected.first,
            case .worktree(let topic) = session.board.nodes[id]?.content,
            topic.location != nil
        else { return nil }
        return (id, topic)
    }

    private var canToggleWorktreeGitChanges: Bool { selectedConfiguredWorktree != nil }

    private var worktreeShowsGitChanges: Bool { selectedConfiguredWorktree?.topic.showsGitChanges == true }

    private var canAddExternalGitChanges: Bool {
        guard let selected = selectedConfiguredWorktree, selected.topic.showsGitChanges else { return false }
        return session.board.canInsertResource(.gitChanges, under: selected.id)
    }

    private func updateActions() {
        workspace?.rememberSelection(selected, for: session.id)
        guard let actions else { return }
        if selected.count <= 1 && actions.hint == Self.singleSelectionHint {
            actions.hint = EditorActions.defaultHint
        }
        actions.zoomLabel = CanvasStyle.zoomLabel(for: camera.scale)
        actions.canEdit = selected.count == 1 && !session.isReadOnly
        actions.canAddProject = canAddProject
        actions.canAddWorktree = canAddWorktree
        actions.canLinkWorktree = canLinkWorktree
        actions.canToggleWorktreeGitChanges = canToggleWorktreeGitChanges
        actions.worktreeShowsGitChanges = worktreeShowsGitChanges
        actions.canAddExternalGitChanges = canAddExternalGitChanges
        let undoManager = editingTextView?.undoManager
        actions.undoTitle = undoManager?.undoMenuItemTitle ?? session.undoTitle
        actions.redoTitle = undoManager?.redoMenuItemTitle ?? session.redoTitle
        actions.isEditingTopic = editingID != nil
        actions.canUndo = undoManager?.canUndo ?? session.canUndo
        actions.canRedo = undoManager?.canRedo ?? session.canRedo
        let node = selected.count == 1 ? selected.first.flatMap { session.board.nodes[$0] } : nil
        actions.canDelete = !selected.isEmpty && !session.isReadOnly
        let siblings = session.isReadOnly ? nil : selectedSiblings
        actions.canPromote = siblings?.parent != nil
        actions.canDemote = siblings?.previous != nil
        actions.canCollapse =
            node?.children.isEmpty == false
            && (!session.isReadOnly || selected.contains(where: expandedAncestors.contains))
        actions.isBranchFocused = branchFocus != nil
        actions.canFocusBranch = branchFocus != nil || (node.flatMap { mapLayout.nodes[$0.id] } != nil)
        actions.canDeriveAgent =
            !session.isReadOnly && node?.content.kind == .text
            && !(editor?.string ?? node?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func changed(refreshingLayout: Bool = false) {
        update(session: session, revision: session.revision, refreshingLayout: refreshingLayout)
        if !refreshingLayout { updateActions() }
        guard let actions else { return }
        if let error = session.editError {
            actions.hint = error
        } else if !actions.isEditingTopic {
            actions.hint = EditorActions.defaultHint
        }
    }

    private func persistCamera() {
        guard hasCamera, branchFocus == nil else { return }
        workspace?.rememberCamera(camera, for: session.id)
    }

    private func cameraChanged(persist: Bool = true) {
        if let gesture = pointerGesture, gesture.branch != nil {
            updateBranchDrag(at: gesture.last)
        }
        render()
        positionEditor()
        actions?.zoomLabel = CanvasStyle.zoomLabel(for: camera.scale)
        if persist { persistCamera() }
    }

    private func localPoint(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    fileprivate func select(_ id: UUID, edit: Bool = false) {
        selected = [id]
        window?.makeFirstResponder(self)
        render()
        updateActions()
        if edit { openNode(id) }
    }

    private func measuredLayout(_ board: MindMapBoard, expanded: Set<UUID> = []) -> MapLayout {
        var measurements = TopicMeasurements()
        return measurements.layout(
            board: board, regularFont: CanvasStyle.font(root: false).fontName,
            branchFont: CanvasStyle.font(depth: 1).fontName,
            rootFont: CanvasStyle.font(root: true).fontName,
            resourceFont: CanvasStyle.resourceTitleFont.fontName,
            expandedAncestors: expanded, checkCancellation: {})
    }

    private var placementLayout: MapLayout {
        if renderedLayout == layoutRequest { return mapLayout }
        // An immediate second command can arrive before the background layout finishes.
        return measuredLayout(session.board, expanded: expandedAncestors)
    }

    private func nextRootPosition(alignedAt x: CGFloat? = nil) -> CGPoint {
        let center = camera.worldPoint(CGPoint(x: bounds.midX, y: bounds.midY))
        return CGPoint(x: x ?? center.x, y: max(center.y, placementLayout.bounds.maxY + MapMetrics.rootGap))
    }

    private func stackedRootPositions(_ ids: [UUID], in layout: MapLayout) -> [UUID: CGPoint] {
        var next = nextRootPosition()
        var positions: [UUID: CGPoint] = [:]
        for id in ids {
            guard let node = layout.nodes[id] else { continue }
            positions[id] = CGPoint(x: next.x, y: next.y + node.frame.minY - node.subtreeBounds.minY)
            next.y += node.subtreeBounds.height + MapMetrics.rootGap
        }
        return positions
    }

    func insertNode(asChild: Bool) {
        finishEditing()
        guard !session.isReadOnly else { return }
        guard selected.count <= 1 else {
            actions?.hint = Self.singleSelectionHint
            return
        }
        guard let current = selected.first else {
            insertRoot()
            return
        }
        let parent = asChild ? current : session.board.parents[current]
        let old = mapLayout.nodes[current]
        let position: CGPoint
        if parent == nil {
            position = nextRootPosition(alignedAt: session.board.roots.first(where: { $0.id == current })?.position.x)
        } else {
            position = CGPoint(x: old?.frame.minX ?? 0, y: (old?.subtreeBounds.maxY ?? 0) + MapMetrics.rootGap)
        }
        guard let result = session.board.inserting(parent: parent, after: asChild ? nil : current, position: position)
        else { return }
        guard session.apply(result.edit, named: asChild ? "Add Child" : "Add Sibling") else {
            changed()
            return
        }
        selected = [result.id]
        changed()
        let frame = CGRect(
            x: asChild ? (old?.frame.maxX ?? position.x) + MapMetrics.horizontalGap : position.x,
            y: asChild ? (old?.frame.minY ?? position.y) : position.y,
            width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight
        )
        beginEditing(result.id, provisionalFrame: frame)
    }

    func insertRoot(at point: CGPoint? = nil) {
        finishEditing()
        guard !session.isReadOnly else { return }
        let position = point ?? nextRootPosition()
        guard let result = session.board.inserting(parent: nil, position: position) else { return }
        guard session.apply(result.edit, named: "Add Root") else {
            changed()
            return
        }
        selected = [result.id]
        changed()
        beginEditing(
            result.id,
            provisionalFrame: CGRect(
                origin: position, size: CGSize(width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight)
            ))
    }

    func deleteSelection() {
        finishEditing(.keepDraft)
        workspace?.commitEdits(in: session.id)
        guard !session.isReadOnly, !selected.isEmpty else { return }
        let first = mapLayout.orderedIDs.first(where: selected.contains)
        let parent = first.flatMap { session.board.parents[$0] }
        if var edit = session.board.deleting(selected) {
            let deletedIDs = Set(edit.nodes.compactMap { $0.node == nil ? $0.id : nil })
            var worktreesToHide = Set<UUID>()
            var externalDirsToForget: [UUID: Set<String>] = [:]
            for id in deletedIDs {
                guard case .gitChanges(let topic) = session.board.nodes[id]?.content,
                    let parentID = session.board.parents[id],
                    !deletedIDs.contains(parentID),
                    case .worktree(let tree) = session.board.nodes[parentID]?.content,
                    let ownDirectory = tree.location?.directory
                else { continue }
                if let externalDir = topic.directory, !externalDir.isEmpty, externalDir != ownDirectory {
                    externalDirsToForget[parentID, default: []].insert(externalDir)
                } else if tree.showsGitChanges {
                    worktreesToHide.insert(parentID)
                }
            }
            if !worktreesToHide.isEmpty || !externalDirsToForget.isEmpty {
                edit.nodes = edit.nodes.map { replacement in
                    let hides = worktreesToHide.contains(replacement.id)
                    let forgotten = externalDirsToForget[replacement.id]
                    guard hides || forgotten != nil, var updated = replacement.node,
                        case .worktree(var updatedTree) = updated.content
                    else { return replacement }
                    if hides { updatedTree.showsGitChanges = false }
                    if let forgotten {
                        for dir in forgotten { updatedTree.forgetExternalGitChanges(directory: dir) }
                    }
                    updated.content = .worktree(updatedTree)
                    return NodeReplacement(id: replacement.id, node: updated)
                }
            }
            if session.apply(edit, named: "Delete Topics") {
                let next = parent.flatMap { session.board.nodes[$0]?.id } ?? session.board.roots[0].id
                selected = [next]
            }
        }
        changed()
    }

    func toggleCollapse() {
        finishEditing()
        guard selected.count == 1, let id = selected.first else { return }
        if expandedAncestors.remove(id) != nil {
            requestLayout()
            return
        }
        session.apply(session.board.togglingCollapse(id), named: "Fold Branch")
        changed()
    }

    func editSelection() { if selected.count == 1, let id = selected.first { openNode(id) } }

    func revealRightPaneNode(_ address: NodeAddress) {
        guard address.boardID == session.id, session.board.nodes[address.nodeID] != nil else { return }
        selected = [address.nodeID]
        revealAfterTerminalResize = address.nodeID
        if renderedLayout != layoutRequest { revealAfterLayout = address.nodeID }
        needsLayout = true
        render()
    }

    func revealTerminalNode(_ address: NodeAddress) {
        revealRightPaneNode(address)
    }

    private func openNode(_ id: UUID) {
        guard let node = session.board.nodes[id] else { return }
        let address = NodeAddress(boardID: session.id, nodeID: id)
        if node.content.kind == .text {
            beginEditing(id)
        } else if node.content.kind == .gitChanges {
            actions?.showGitChanges(at: address)
        } else if workspace?.canOpenAgent(at: address) == true {
            actions?.showTerminal(at: address)
        } else {
            configureNode(id)
        }
    }

    func configureNode(_ id: UUID) {
        finishEditing()
        guard let workspace, !session.isReadOnly,
            let node = session.board.nodes[id], node.content.kind != .text
        else { return }
        let address = NodeAddress(boardID: session.id, nodeID: id)
        if node.content.kind == .gitChanges {
            actions?.showGitChanges(at: address)
            return
        }
        if workspace.agentRuns[address]?.state.isActive == true {
            actions?.showTerminal(at: address)
            return
        }
        guard let frame = mapLayout.nodes[id]?.frame else {
            configureAfterLayout = id
            return
        }
        closeNodeForm()
        workspace.formClosers[address]?.1()
        if case .worktree(let worktree) = node.content, worktree.location == nil,
            worktree.choice.mode != .existing || session.board.context(above: id).worktreeID != nil
        {
            guard !pendingWorktreeCreations.contains(address), !workspace.operations.contains(address) else { return }
            if worktree.choice.mode == .existing {
                workspace.updateDraft(at: address, content: .draft(.worktree))
            }
            beginWorktreeNameEditing(id, frame: frame, workspace: workspace)
            return
        }
        reveal(frame)
        selected = [id]
        let lease = UUID()
        formLease = lease
        formAddress = address
        workspace.formClosers[address] = (lease, { [weak self] in self?.closeNodeForm() })
        let model = NodeFormModel(
            address: address, session: session, workspace: workspace,
            close: { [weak self] in
                if self?.formLease == lease { self?.closeNodeForm() }
            },
            showNode: { [weak self] in self?.configureNode($0) },
            showTerminal: { [weak self] in
                if self?.formLease == lease { self?.actions?.showTerminal(at: address) }
            })
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: NodeForm(model: model))
        nodePopover = popover
        nodeFormModel = model
        let anchor = viewRect(frame)
        var edge = NSRectEdge.maxX
        if let content = window?.contentView {
            let windowRect = convert(anchor, to: content)
            let right = content.bounds.maxX - windowRect.maxX
            let left = windowRect.minX - content.bounds.minX
            if right < CanvasStyle.formWidth + CanvasStyle.formPadding && left > right {
                edge = .minX
            }
        }
        popover.show(relativeTo: anchor, of: self, preferredEdge: edge)
        render()
        updateActions()
    }

    private func closeNodeForm() {
        let popover = nodePopover
        clearNodeForm()
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === nodePopover { clearNodeForm() }
    }

    private func clearNodeForm() {
        if let address = formAddress, workspace?.formClosers[address]?.0 == formLease {
            workspace?.formClosers.removeValue(forKey: address)
        }
        formLease = nil
        formAddress = nil
        nodeFormModel = nil
        nodePopover = nil
    }

    func insertResource(_ kind: NodeKind, at point: CGPoint? = nil, source: UUID? = nil, linkWorktree: Bool = false) {
        guard !session.isReadOnly, kind != .text, kind != .gitChanges, kind != .project || canAddProject,
            kind != .worktree || (linkWorktree ? canLinkWorktree : canAddWorktree)
        else { return }
        finishEditing()
        closeNodeForm()
        guard selected.count <= 1 else {
            actions?.hint = "Select one topic to add a resource."
            return
        }
        var parent = selected.first
        let content: NodeContent
        if let source, let text = session.board.nodes[source]?.text {
            content = .agent(AgentTopic(task: text, sourceTextID: source))
            parent = source
        } else if kind == .worktree {
            var worktree = WorktreeTopic()
            if linkWorktree {
                worktree.choice.mode = .existing
            } else {
                guard let worktreeParent = selectedWorktreeParent else { return }
                parent = worktreeParent
            }
            content = .worktree(worktree)
        } else {
            content = .draft(kind)
        }
        let position = parent == nil ? (point ?? nextRootPosition()) : .zero
        guard
            let result = session.board.inserting(
                MapNode(content: content), parent: parent, position: position)
        else { return }
        guard session.apply(result.edit, named: "Add \(kind.title)") else {
            changed()
            return
        }
        selected = [result.id]
        revealAfterLayout = result.id
        configureAfterLayout = result.id
        changed()
    }

    func toggleWorktreeGitChanges(_ explicitWorktreeID: UUID? = nil) {
        guard let workspace, !session.isReadOnly else { return }
        let worktreeID = explicitWorktreeID ?? selectedConfiguredWorktree?.id
        guard let worktreeID, case .worktree(let topic) = session.board.nodes[worktreeID]?.content,
            topic.location != nil
        else { return }
        finishEditing()
        closeNodeForm()
        let next = !topic.showsGitChanges
        if workspace.setWorktreeShowsGitChanges(next, for: worktreeID, in: session) {
            changed()
            if next {
                Task { [weak self] in
                    guard let self, let workspace = self.workspace else { return }
                    await workspace.syncGitChanges(in: self.session)
                    if workspace.board(self.session.id) === self.session,
                        !workspace.hasAnyGitChanges(under: worktreeID, in: self.session.board),
                        self.actions?.hint == EditorActions.defaultHint
                    {
                        self.actions?.hint = "Git Changes enabled · No changes in this worktree yet"
                    }
                }
            }
        }
    }

    func chooseExternalGitChanges(under explicitWorktreeID: UUID? = nil) {
        guard !session.isReadOnly else { return }
        let worktreeID = explicitWorktreeID ?? selectedConfiguredWorktree?.id
        guard let worktreeID, let node = session.board.nodes[worktreeID],
            case .worktree(let tree) = node.content, tree.location != nil
        else { return }
        finishEditing()
        closeNodeForm()
        let panel = NSOpenPanel()
        panel.title = "Track Git Repository or Worktree"
        panel.prompt = "Track"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let projectDir = session.board.context(above: worktreeID).project?.directory ?? tree.location?.directory {
            panel.directoryURL = URL(fileURLWithPath: projectDir).deletingLastPathComponent()
        }
        panel.begin { [weak self] response in
            guard response == .OK, let path = panel.url?.path, let self else { return }
            Task { await self.attachExternalGitChanges(directory: path, under: worktreeID) }
        }
    }

    func attachExternalGitChanges(directory path: String, under worktreeID: UUID) async {
        guard let workspace else { return }
        do {
            let result = try await workspace.attachGitChanges(directory: path, under: worktreeID, in: session)
            selected = [result.id]
            revealAfterLayout = result.id
            changed()
            actions?.showGitChanges(at: NodeAddress(boardID: session.id, nodeID: result.id))
        } catch {
            actions?.hint = error.localizedDescription
        }
    }

    func deriveAgent() {
        guard !session.isReadOnly, editor?.hasMarkedText() != true, selected.count == 1, let id = selected.first,
            session.board.nodes[id]?.content.kind == .text
        else { return }
        finishEditing()
        guard let source = session.board.nodes[id], !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        if let draft = source.children.first(where: { child in
            guard case .agent(let agent) = session.board.nodes[child]?.content else { return false }
            return agent.sourceTextID == id && !agent.isConfigured
        }) {
            if source.isCollapsed {
                session.apply(session.board.togglingCollapse(id), named: "Expand Branch")
                configureAfterLayout = draft
                changed()
            } else {
                configureNode(draft)
            }
        } else {
            insertResource(.agent, source: id)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 || event.keyCode == 76, modifiers.contains(.command),
            modifiers.intersection([.option, .shift, .control]).isEmpty,
            window?.firstResponder === self || (editor != nil && window?.firstResponder === editor),
            editor?.hasMarkedText() != true, actions?.canDeriveAgent == true
        {
            deriveAgent()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func groupSelection() {
        finishEditing()
        guard !session.isReadOnly, !selected.isEmpty else { return }
        let frame = mapLayout.orderedIDs.first(where: selected.contains).flatMap { mapLayout.nodes[$0]?.frame }
        guard let group = session.board.groupingBranches(selected) else {
            actions?.hint = "Keep projects, worktrees and Agents with their current working directories."
            return
        }
        guard session.apply(group.edit, named: "Group Under New Topic") else {
            changed()
            return
        }
        selected = [group.id]
        revealAfterLayout = group.id
        changed()
        beginEditing(
            group.id,
            provisionalFrame: frame
                ?? CGRect(
                    origin: .zero,
                    size: CGSize(width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight)))
    }

    private var selectedSiblings: (ids: [UUID], parent: UUID?, previous: UUID?)? {
        let board = session.board
        let ids = board.topLevelSelection(selected)
        guard let first = ids.first else { return nil }
        let parent = board.parents[first]
        guard ids.allSatisfy({ board.parents[$0] == parent }) else { return nil }
        let siblings = parent.flatMap { board.nodes[$0]?.children } ?? board.roots.map(\.id)
        guard let index = siblings.firstIndex(of: first) else { return nil }
        return (ids, parent, index > 0 ? siblings[index - 1] : nil)
    }

    func changeLevel(promoting: Bool) {
        finishEditing()
        let board = session.board
        guard !session.isReadOnly, let siblings = selectedSiblings else { return }
        let ids = siblings.ids
        let edit: BoardEdit?
        if promoting {
            guard let parent = siblings.parent else { return }
            let grandparent = board.parents[parent]
            let siblings = grandparent.flatMap { board.nodes[$0]?.children } ?? board.roots.map(\.id)
            guard let index = siblings.firstIndex(of: parent) else { return }
            edit = board.movingBranches(
                Set(ids), to: grandparent, at: index + 1,
                positions: grandparent == nil ? stackedRootPositions(ids, in: placementLayout) : [:])
        } else {
            guard let previous = siblings.previous else { return }
            edit = board.movingBranches(Set(ids), to: previous)
        }
        guard let edit else {
            actions?.hint = "Keep projects, worktrees and Agents with their current working directories."
            return
        }
        if session.apply(edit, named: promoting ? "Promote Topics" : "Demote Topics") {
            selected = Set(ids)
            revealAfterLayout = ids.first
        }
        changed()
    }

    func moveSelection(by offset: Int) {
        finishEditing()
        guard selected.count == 1, let id = selected.first, !session.isReadOnly else { return }
        let parent = session.board.parents[id]
        let siblings = parent.flatMap { session.board.nodes[$0]?.children } ?? session.board.roots.map(\.id)
        guard let current = siblings.firstIndex(of: id), siblings.indices.contains(current + offset) else { return }
        if parent == nil {
            var roots = session.board.roots
            let position = roots[current].position
            roots[current].position = roots[current + offset].position
            roots[current + offset].position = position
            roots.swapAt(current, current + offset)
            session.apply(BoardEdit(roots: roots), named: "Reorder Root")
        } else {
            session.apply(session.board.moving(id, to: parent, at: current + offset), named: "Reorder Branch")
        }
        changed()
    }

    private func beginEditing(_ id: UUID, provisionalFrame: CGRect? = nil) {
        finishEditing()
        pendingFit = false
        guard !session.isReadOnly, session.board.nodes[id]?.content.kind == .text,
            let frame = mapLayout.nodes[id]?.frame ?? provisionalFrame
        else {
            return
        }
        let token = workspace?.beginEditing(nodeID: id, boardID: session.id) { [weak self] in
            self?.finishEditing()
        }
        guard let node = session.board.nodes[id] else {
            if let token { workspace?.endEditing(nodeID: id, boardID: session.id, token: token) }
            return
        }
        selected = [id]
        let hasPlacement = mapLayout.nodes[id] != nil
        if hasPlacement { revealForEditing(frame) }
        let depth = topicDepth(of: id)
        let isRoot = depth == 0
        let text = TopicTextView(usingTextLayoutManager: true)
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.lineFragmentPadding = 0
        text.textContainerInset = NSSize(width: MapMetrics.horizontalPadding, height: MapMetrics.verticalPadding)
        text.drawsBackground = true
        text.backgroundColor = CanvasStyle.cardBackgroundColor
        text.textColor = .labelColor
        text.insertionPointColor = .controlAccentColor
        text.font = CanvasStyle.font(depth: depth)
        text.string = node.text
        text.delegate = self
        text.setAccessibilityLabel("Topic text")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = text
        let backdrop = TopicEditorBackdrop()
        backdrop.alphaValue = hasPlacement ? 1 : 0
        backdrop.wantsLayer = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backdrop.layer?.backgroundColor = CanvasStyle.cardBackgroundColor.cgColor
            backdrop.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
        backdrop.layer?.cornerRadius = CanvasStyle.nodeCornerRadius(root: isRoot, isResource: false)
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        backdrop.addSubview(scroll)
        clearHover()
        edit = InlineEdit(
            id: id, token: token, originalText: node.text,
            input: .topic(TopicEditor(view: text, scroll: scroll, backdrop: backdrop, frame: frame)))
        nativeHost.addSubview(backdrop)
        updateDraftSize()
        positionEditor()
        window?.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
        actions?.hint = "Return to finish · Option-Return for a new line · Escape to cancel"
        render()
        updateActions()
    }

    private func beginWorktreeNameEditing(_ id: UUID, frame: CGRect, workspace: WorkspaceStore) {
        let token = workspace.beginEditing(nodeID: id, boardID: session.id) { [weak self] in
            self?.finishEditing(.keepDraft)
        }
        guard let node = session.board.nodes[id], let draft = node.worktreeCreationDraft,
            let suggestion = node.worktreeNameSuggestion
        else {
            workspace.endEditing(nodeID: id, boardID: session.id, token: token)
            return
        }
        let field = NSTextField(string: draft.choice.branch)
        field.placeholderString = suggestion
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Worktree name")
        field.setAccessibilityHelp(
            "Tab accepts the suggested name. Press Return or leave the field to create the worktree.")

        edit = InlineEdit(id: id, token: token, originalText: draft.choice.branch, input: .worktree(field))
        pendingFit = false
        selected = [id]
        nativeHost.addSubview(field)
        revealForEditing(frame)
        positionEditor()
        field.selectText(nil)
        actions?.hint = Self.worktreeNameHint
        render()
        updateActions()
    }

    private func revealForEditing(_ frame: CGRect) {
        let availableWidth = max(bounds.width - CanvasStyle.fitPadding * 2, MapMetrics.minimumNodeWidth)
        let maximumEditingScale = min(1.5, availableWidth / frame.width)
        let editingScale = min(camera.scale < 0.75 ? 1 : camera.scale, maximumEditingScale)
        if editingScale != camera.scale {
            camera.zoom(to: editingScale, around: camera.viewPoint(CGPoint(x: frame.midX, y: frame.midY)))
        }
        reveal(frame)
    }

    private func updateDraftSize() {
        guard let edit, let topic = edit.topic else { return }
        let draft = NSAttributedString(
            string: topic.view.string, attributes: [.font: topic.view.font ?? CanvasStyle.font(root: false)])
        let size = TextLayoutService.topicSize(for: draft)
        topic.draftSize = size
        let savedSize = savedLayout?.layout.nodes[edit.id]?.frame.size ?? topic.provisionalFrame.size
        let geometry = size == savedSize ? nil : DraftGeometry(id: edit.id, editID: edit.generation, size: size)
        if edit.draft != geometry {
            self.edit?.draft = geometry
            requestLayout()
        }
    }

    private func positionEditor() {
        if let field = worktreeNameField, let id = editingID, let placement = mapLayout.nodes[id] {
            let scale = camera.scale
            let frame = viewRect(placement.frame)
            let padding = MapMetrics.horizontalPadding * scale
            let titleX = frame.minX + padding + MapMetrics.resourceIconInset * scale
            let titleHeight = frame.height - (MapMetrics.resourceDetailHeight + MapMetrics.verticalPadding * 2) * scale
            let fontSize = MapMetrics.fontSize * scale
            if field.font?.pointSize != fontSize {
                field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            }
            field.frame = CGRect(
                x: titleX, y: frame.minY + MapMetrics.verticalPadding * scale,
                width: max(1, frame.maxX - titleX - padding / 2), height: titleHeight)
            return
        }
        guard let edit, let topic = edit.topic else { return }
        let editor = topic.view
        let scroll = topic.scroll
        let backdrop = topic.backdrop
        let placement = mapLayout.nodes[edit.id]
        let worldFrame = placement?.frame ?? topic.provisionalFrame
        let wasUnplaced = backdrop.alphaValue == 0
        backdrop.alphaValue = placement == nil ? 0 : 1
        if placement != nil, wasUnplaced { revealForEditing(worldFrame) }
        // Scale the view after laying out the text at the canvas's base font size.
        let inset = editor.textContainerInset
        let draftSize = topic.draftSize
        let availableWidth = max(bounds.width - fitPadding * 2, MapMetrics.minimumNodeWidth)
        let availableHeight = max(
            CanvasStyle.editorMinimumHeight, min(bounds.height - fitPadding * 2, CanvasStyle.editorMaximumHeight))
        var editingScale = camera.scale
        if worldFrame.width * editingScale > availableWidth {
            editingScale =
                availableWidth / (MapMetrics.maximumTextWidth + inset.width + MapMetrics.cappedTextTrailingPadding)
        }
        if worldFrame.height * editingScale > availableHeight {
            editingScale = availableHeight / (MapMetrics.maximumTextHeight + inset.height * 2)
        }
        if editingScale < camera.scale {
            camera.zoom(to: editingScale, around: camera.viewPoint(worldFrame.origin))
            cameraChanged()
            return
        }
        // Lay out at the final wrapping width, but clip to the space the tree has already assigned.
        let textWidth = draftSize.width - inset.width - MapMetrics.textTrailingPadding(at: draftSize.height)
        let textSize = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        if editor.textContainer?.size != textSize { editor.textContainer?.size = textSize }
        let content = editor.measureContent()
        let needsScrolling = content.height + inset.height * 2 > worldFrame.height
        backdrop.frame = viewRect(worldFrame)
        backdrop.bounds = CGRect(origin: .zero, size: worldFrame.size)
        backdrop.layer?.borderWidth = CanvasStyle.selectedBorderWidth / max(editingScale, 0.5)
        scroll.hasVerticalScroller = needsScrolling
        scroll.frame = backdrop.bounds
        scroll.tile()
        let documentWidth = max(scroll.contentSize.width, inset.width + textWidth)
        if editor.frame.width != documentWidth {
            editor.setFrameSize(CGSize(width: documentWidth, height: editor.frame.height))
        }
        if editor.positionContent(
            using: content, in: scroll.contentSize.height, topicHeight: worldFrame.height, padding: inset.height)
        {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if needsScrolling || documentWidth > scroll.contentSize.width {
            editor.scrollRangeToVisible(editor.selectedRange())
        }
        if placement != nil { reveal(worldFrame) }
    }

    private func positionCommittedEditors() {
        for (id, preview) in committedEditors {
            guard session.board.nodes[id]?.text == preview.text else {
                preview.backdrop.removeFromSuperview()
                committedEditors.removeValue(forKey: id)
                continue
            }
            let frame = viewRect(preview.worldFrame)
            if preview.backdrop.frame != frame {
                preview.backdrop.frame = frame
                preview.backdrop.bounds = preview.bounds
            }
        }
    }

    private func clearCommittedEditors() {
        for preview in committedEditors.values { preview.backdrop.removeFromSuperview() }
        committedEditors.removeAll()
    }

    private func finishEditing(_ completion: EditingCompletion = .blur, restoringFocus: Bool = true) {
        guard !finishingEdit, let edit else { return }
        finishingEdit = true
        let id = edit.id
        let commit = completion != .cancel
        let field = worktreeNameField
        let textView = editor
        let backdrop = edit.topic?.backdrop
        let text = editingTextView?.string ?? field?.stringValue ?? edit.originalText
        editor?.delegate = nil
        field?.delegate = nil
        self.edit = nil
        field?.removeFromSuperview()
        if let token = edit.token { workspace?.endEditing(nodeID: id, boardID: session.id, token: token) }
        var keepsBackdrop = false
        if commit && text != edit.originalText {
            if field != nil, let node = session.board.nodes[id] {
                let address = NodeAddress(boardID: session.id, nodeID: id)
                workspace?.updateDraft(at: address, content: node.applyingInlineText(text).content)
                if renderedLayout?.revision != session.layoutRevision { revealAfterLayout = id }
            } else {
                keepsBackdrop =
                    session.apply(session.board.replacingText(id, with: text), named: "Edit Text")
                    && renderedLayout?.revision != session.layoutRevision
            }
        }
        if restoringFocus {
            window?.makeFirstResponder(self)
        } else if let textView, window?.firstResponder === textView {
            window?.makeFirstResponder(nil)
        }
        if keepsBackdrop, let backdrop {
            // Keep the final edit visible until its text and geometry can be presented together.
            backdrop.acceptsInput = false
            textView?.isEditable = false
            textView?.isSelectable = false
            let preview = CommittedEditor(
                backdrop: backdrop, worldFrame: camera.worldRect(backdrop.frame), bounds: backdrop.bounds, text: text)
            committedEditors.updateValue(preview, forKey: id)?.backdrop.removeFromSuperview()
        } else {
            backdrop?.removeFromSuperview()
        }
        finishingEdit = false
        actions?.hint = EditorActions.defaultHint
        if let savedLayout, savedLayout.request == layoutRequest {
            presentation = LayoutPresentation(
                request: savedLayout.request, board: session.board, layout: savedLayout.layout)
        }
        changed(refreshingLayout: true)
        if field != nil && (completion == .blur || completion == .submit) {
            createWorktree(id, refocusOnFailure: completion == .submit)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let source = notification.object as? NSTextView, source === editor else { return }
        updateDraftSize()
        positionEditor()
        if let edit, let token = edit.token, !source.hasMarkedText() {
            workspace?.rememberDraft(source.string, nodeID: edit.id, boardID: session.id, token: token)
        }
        updateActions()
    }
    func textDidEndEditing(_ notification: Notification) {
        guard let source = notification.object as? NSTextView, source === editor else { return }
        finishEditing()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard textView === editor, !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.intersection([.option, .shift]).isEmpty == false { return false }
            finishEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishEditing(.cancel)
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) {
            finishEditing()
            insertNode(asChild: true)
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === worktreeNameField,
            let edit, let token = edit.token, editingTextView?.hasMarkedText() != true
        else { return }
        workspace?.rememberDraft(
            editingTextView?.string ?? field.stringValue, nodeID: edit.id, boardID: session.id, token: token)
        actions?.hint = Self.worktreeNameHint
        updateActions()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === worktreeNameField else { return }
        finishEditing(restoringFocus: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard let field = worktreeNameField, control === field, !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.insertTab(_:)):
            if textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let suggestion = field.placeholderString
            {
                let range = NSRange(location: 0, length: textView.string.utf16.count)
                textView.insertText(suggestion, replacementRange: range)
                textView.selectAll(nil)
            }
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty != false {
                finishEditing(.submit)
            }
        case #selector(NSResponder.cancelOperation(_:)):
            finishEditing(.cancel)
        default:
            return false
        }
        return true
    }

    private func createWorktree(_ id: UUID, refocusOnFailure: Bool) {
        guard let workspace, let draft = session.board.nodes[id]?.worktreeCreationDraft else { return }
        let address = NodeAddress(boardID: session.id, nodeID: id)
        guard !workspace.operations.contains(address), pendingWorktreeCreations.insert(address).inserted else { return }
        let progress = "Creating Worktree…"
        actions?.hint = progress
        Task { [weak self] in
            let failure: String?
            do {
                try await workspace.saveWorktree(draft, at: address)
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            guard let self else { return }
            self.pendingWorktreeCreations.remove(address)
            guard self.session.id == address.boardID, self.editingID == nil else { return }
            if let failure {
                if refocusOnFailure, self.selected == [id], self.nodePopover == nil,
                    self.session.board.nodes[id]?.worktreeCreationDraft != nil
                {
                    self.configureNode(id)
                }
                self.actions?.hint = failure
            } else if self.actions?.hint == progress {
                self.actions?.hint = EditorActions.defaultHint
            }
        }
    }

    private func reveal(_ frame: CGRect) {
        let projected = viewRect(frame)
        let padding = fitPadding
        let inset = bounds.insetBy(dx: padding, dy: padding)
        var delta = CGPoint.zero
        if projected.width > inset.width {
            delta.x = inset.midX - projected.midX
        } else if projected.minX < inset.minX {
            delta.x = inset.minX - projected.minX
        } else if projected.maxX > inset.maxX {
            delta.x = inset.maxX - projected.maxX
        }
        if projected.height > inset.height {
            delta.y = inset.midY - projected.midY
        } else if projected.minY < inset.minY {
            delta.y = inset.minY - projected.minY
        } else if projected.maxY > inset.maxY {
            delta.y = inset.maxY - projected.maxY
        }
        guard abs(delta.x) > 0.5 || abs(delta.y) > 0.5 else { return }
        camera.translation.x += delta.x
        camera.translation.y += delta.y
        cameraChanged()
    }

    fileprivate func viewRect(_ world: CGRect) -> CGRect {
        CGRect(
            origin: camera.viewPoint(world.origin),
            size: CGSize(width: world.width * camera.scale, height: world.height * camera.scale))
    }

    func zoom(by factor: CGFloat) { setZoom(camera.scale * factor) }
    func setZoom(_ scale: CGFloat) {
        closeNodeForm()
        finishEditing()
        camera.zoom(to: scale, around: CGPoint(x: bounds.midX, y: bounds.midY))
        hasCamera = true
        cameraChanged()
    }

    func fitContent() {
        finishEditing()
        guard !mapLayout.nodes.isEmpty, renderedLayout == layoutRequest else {
            pendingFit = true
            return
        }
        let content = branchFocus.flatMap { mapLayout.nodes[$0.root]?.subtreeBounds } ?? mapLayout.bounds
        camera.fit(content, in: bounds, padding: fitPadding)
        hasCamera = true
        cameraChanged()
    }

    func toggleBranchFocus() {
        if branchFocus != nil {
            endBranchFocus()
        } else {
            focusSelectedBranch()
        }
        focusCanvas()
        updateActions()
    }

    private func focusSelectedBranch() {
        guard selected.count == 1, let id = selected.first, mapLayout.nodes[id] != nil else { return }
        prepareForFind()
        branchFocus = BranchFocus(
            root: id, previousCamera: branchFocus?.previousCamera ?? camera,
            topics: session.board.descendants(of: id))
        fitContent()
        focusCanvas()
        updateActions()
    }

    private func endBranchFocus() {
        guard let focus = branchFocus else { return }
        branchFocus = nil
        camera = focus.previousCamera
        pendingFit = false
        cameraChanged()
        updateActions()
    }

    func prepareForFind() {
        closeNodeForm()
        finishEditing(restoringFocus: false)
        if pointerGesture != nil {
            resetPointerGesture()
            render()
        }
    }

    func focusCanvas() { window?.makeFirstResponder(self) }

    func jumpToTopic(_ id: UUID, focusingCanvas: Bool = true) {
        guard session.board.nodes[id] != nil else { return }
        prepareForFind()
        if let focus = branchFocus, !focus.topics.contains(id) { endBranchFocus() }
        let parents = session.board.parents
        var parent = parents[id]
        while let ancestor = parent {
            if session.board.nodes[ancestor]?.isCollapsed == true {
                expandedAncestors.insert(ancestor)
            }
            parent = parents[ancestor]
        }
        selected = [id]
        if focusingCanvas { focusCanvas() }
        if renderedLayout == layoutRequest, let frame = mapLayout.nodes[id]?.frame {
            centerTopic(frame)
            updateActions()
        } else {
            pendingFit = false
            jumpAfterLayout = id
            requestLayout()
        }
    }

    private func centerTopic(_ frame: CGRect) {
        camera.fit(frame, in: bounds, padding: fitPadding, maximumZoom: max(1, camera.scale))
        hasCamera = true
        cameraChanged()
    }

    private var fitPadding: CGFloat {
        let shortSide = min(bounds.width, bounds.height)
        return min(
            CanvasStyle.fitPadding, max(CanvasStyle.minimumFitPadding, shortSide * CanvasStyle.fitPaddingFraction))
    }

    override func scrollWheel(with event: NSEvent) {
        closeNodeForm()
        actions?.activateTarget()
        finishEditing()
        clearHover()
        if event.modifierFlags.contains(.command) {
            camera.zoom(to: camera.scale * exp(event.scrollingDeltaY * 0.01), around: localPoint(event))
        } else {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            camera.translation.x += event.scrollingDeltaX * multiplier
            camera.translation.y += event.scrollingDeltaY * multiplier
        }
        hasCamera = true
        cameraChanged()
    }

    override func magnify(with event: NSEvent) {
        closeNodeForm()
        actions?.activateTarget()
        finishEditing()
        clearHover()
        camera.zoom(to: camera.scale * (1 + event.magnification), around: localPoint(event))
        hasCamera = true
        cameraChanged()
    }

    override func mouseDown(with event: NSEvent) {
        closeNodeForm()
        actions?.activateTarget()
        finishEditing()
        window?.makeFirstResponder(self)
        let point = localPoint(event)
        let world = camera.worldPoint(point)
        contextPoint = world
        let plainClick = isUnmodifiedLeftButton(event) && !isSpaceDown
        if plainClick, let id = agentSummaryHitTest(world) {
            showAgentSummary(id)
            return
        }
        if plainClick, let id = disclosureHitTest(world) {
            selected = [id]
            toggleCollapse()
            return
        }
        let id = mapLayout.hitTest(world).flatMap { session.board.nodes[$0]?.id }
        if event.clickCount == 2, plainClick {
            if let id { select(id, edit: true) } else { insertRoot(at: world) }
            return
        }
        let isPanning = isSpaceDown || event.buttonNumber == 2 || (id == nil && !event.modifierFlags.contains(.shift))
        let mode: PointerGesture.Mode
        if isPanning {
            mode = .pan
        } else if id == nil {
            mode = .marquee(selected)
        } else {
            mode = .branches
        }
        pointerGesture = PointerGesture(
            start: point, worldStart: world, last: point,
            phase: .pressed(node: id, selectsOnRelease: plainClick, mode: mode))
        if let id, !isPanning {
            if event.modifierFlags.contains(.command) {
                if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
            } else if !selected.contains(id), !event.modifierFlags.contains(.shift) {
                selected = [id]
            }
        }
        render()
        updateActions()
    }

    override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    override func mouseDragged(with event: NSEvent) {
        guard var gesture = pointerGesture else { return }
        let point = localPoint(event)
        let start = gesture.start
        if case .pressed(let node, _, let mode) = gesture.phase {
            guard hypot(point.x - start.x, point.y - start.y) >= CanvasStyle.dragThreshold else { return }
            gesture.phase = beginPointerDrag(from: node, mode: mode)
        }
        let previous = gesture.last
        gesture.last = point
        pointerGesture = gesture
        switch gesture.phase {
        case .panning:
            camera.translation.x += point.x - previous.x
            camera.translation.y += point.y - previous.y
            hasCamera = true
            cameraChanged()
            NSCursor.closedHand.set()
        case .marquee(let originalSelection):
            let rect = CGRect(
                x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x),
                height: abs(point.y - start.y))
            selected = originalSelection.union(mapLayout.visibleNodes(in: camera.worldRect(rect)))
            renderer.showMarquee(rect)
            render()
            updateActions()
        case .dragging:
            updateBranchDrag(at: point)
            updateDragPan(at: point)
            render()
        case .pressed, .ignored:
            break
        }
    }

    private func beginPointerDrag(from node: UUID?, mode: PointerGesture.Mode) -> PointerGesture.Phase {
        clearHover()
        switch mode {
        case .pan:
            return .panning
        case .marquee(let originalSelection):
            return .marquee(originalSelection)
        case .branches:
            guard !session.isReadOnly, let node, session.board.nodes[node] != nil else { return .ignored }
            if !selected.contains(node) { selected = [node] }
            guard let drag = BranchDrag(selection: selected, board: session.board) else { return .ignored }
            return .dragging(drag)
        }
    }

    private func updateDragPan(at point: CGPoint) {
        guard CanvasStyle.dragPanVelocity(at: point, in: bounds) != .zero else {
            dragPanTask?.cancel()
            dragPanTask = nil
            return
        }
        guard dragPanTask == nil else { return }
        dragPanTask = Task { [weak self] in
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(16))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                let elapsed = previous.duration(to: now).components
                let seconds = min(0.05, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
                guard self.panDuringDrag(seconds: seconds) else {
                    self.dragPanTask = nil
                    return
                }
                previous = now
            }
        }
    }

    private func panDuringDrag(seconds: CGFloat) -> Bool {
        guard let gesture = pointerGesture, var drag = gesture.branch else { return false }
        let velocity = CanvasStyle.dragPanVelocity(at: gesture.last, in: bounds)
        guard velocity != .zero else { return false }
        camera.translation.x += velocity.dx * seconds
        camera.translation.y += velocity.dy * seconds
        drag.didPan = true
        pointerGesture?.phase = .dragging(drag)
        cameraChanged(persist: false)
        return true
    }

    @discardableResult
    private func updateBranchDrag(at point: CGPoint) -> BranchDrag? {
        guard let gesture = pointerGesture, var drag = gesture.branch else { return nil }
        let world = camera.worldPoint(point)
        drag.offset = CGSize(width: world.x - gesture.worldStart.x, height: world.y - gesture.worldStart.y)
        let target = drag.target(at: world, layout: mapLayout, board: session.board, scale: camera.scale)
        drag.target = target
        pointerGesture?.phase = .dragging(drag)
        let hint: String
        switch target {
        case .root:
            hint = drag.rootIDs == drag.ids ? "Release to move" : "Release to make a root topic"
        case .child:
            hint = "Release to attach as a child"
        case .sibling:
            hint = "Release to insert at the line"
        case .invalid(let problem):
            hint = problem?.message ?? "A branch cannot be moved into itself."
        }
        if case .invalid = target {
            NSCursor.operationNotAllowed.set()
        } else {
            NSCursor.arrow.set()
        }
        if actions?.dropHint != hint { actions?.dropHint = hint }
        return drag
    }

    private var dropIndicator: MapDropIndicator? {
        switch pointerGesture?.branch?.target {
        case .child(let id):
            return mapLayout.nodes[id].map {
                let isResource = session.board.nodes[id]?.content.kind != .text
                let radius = CanvasStyle.nodeCornerRadius(root: $0.depth == 0, isResource: isResource)
                return .child(viewRect($0.frame), radius: radius * camera.scale)
            }
        case .sibling(let id, let after):
            guard let frame = mapLayout.nodes[id]?.frame else { return nil }
            let gap = MapMetrics.verticalGap / 2
            let y = after ? frame.maxY + gap : frame.minY - gap
            return .sibling(viewRect(CGRect(x: frame.minX, y: y, width: frame.width, height: 0)))
        default:
            return nil
        }
    }

    private func resetPointerGesture() {
        dragPanTask?.cancel()
        dragPanTask = nil
        if pointerGesture?.branch?.didPan == true { persistCamera() }
        pointerGesture = nil
        clearHover()
        actions?.dropHint = nil
        renderer.showMarquee(nil)
        renderer.showDropTarget(nil)
        NSCursor.arrow.set()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            resetPointerGesture()
            render()
            updateActions()
        }
        if case .pressed(let node, let selectsOnRelease, _) = pointerGesture?.phase {
            if selectsOnRelease {
                if let id = node {
                    if session.board.nodes[id] != nil {
                        selected = [id]
                    } else {
                        selected.remove(id)
                    }
                } else {
                    selected.removeAll()
                }
            }
            return
        }
        guard let drag = updateBranchDrag(at: localPoint(event)) else { return }
        let positions = Dictionary(
            uniqueKeysWithValues: drag.ids.compactMap { id -> (UUID, CGPoint)? in
                guard let placement = mapLayout.nodes[id] else { return nil }
                return (
                    id,
                    CGPoint(x: placement.frame.minX + drag.offset.width, y: placement.frame.minY + drag.offset.height)
                )
            })
        let edit: BoardEdit?
        switch drag.target {
        case .child(let parent):
            edit = session.board.movingBranches(drag.ids, to: parent)
        case .sibling(let target, let after):
            guard session.board.nodes[target] != nil else { return }
            let parent = session.board.parents[target]
            let siblings = parent.flatMap { session.board.nodes[$0]?.children } ?? session.board.roots.map(\.id)
            let filtered = siblings.filter { !drag.ids.contains($0) }
            let index = (filtered.firstIndex(of: target) ?? filtered.count) + (after ? 1 : 0)
            edit = session.board.movingBranches(drag.ids, to: parent, at: index, positions: positions)
        case .invalid(let problem):
            if let problem { actions?.hint = problem.message }
            return
        case .root:
            edit = session.board.movingBranches(drag.ids, to: nil, positions: positions)
        case nil:
            return
        }
        if session.apply(edit, named: "Move Branch") { actions?.hint = EditorActions.defaultHint }
        changed()
    }

    private func isUnmodifiedLeftButton(_ event: NSEvent) -> Bool {
        event.buttonNumber == 0 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    override func mouseMoved(with event: NSEvent) {
        let point = camera.worldPoint(localPoint(event))
        let disclosure = disclosureHitTest(point)
        let summary = agentSummaryHitTest(point)
        let hovered = disclosure ?? hoverNodeHitTest(point)
        if hoveredNodeID != hovered || hoveredDisclosureID != disclosure {
            hoveredNodeID = hovered
            hoveredDisclosureID = disclosure
            render()
        }
        if isSpaceDown {
            NSCursor.openHand.set()
        } else if summary != nil || disclosure != nil {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHover(rerender: true)
        super.mouseExited(with: event)
    }

    private func clearHover(rerender: Bool = false) {
        guard hoveredNodeID != nil || hoveredDisclosureID != nil else { return }
        hoveredNodeID = nil
        hoveredDisclosureID = nil
        if rerender { render() }
    }

    private func topicDepth(of id: UUID) -> Int {
        if let placement = mapLayout.nodes[id] { return placement.depth }
        var depth = 0
        var current = session.board.parents[id]
        while let parent = current {
            depth += 1
            current = session.board.parents[parent]
        }
        return depth
    }

    private func hoverNodeHitTest(_ point: CGPoint) -> UUID? {
        if let direct = mapLayout.hitTest(point) { return direct }
        guard camera.scale >= CanvasStyle.textDetailScale else { return nil }
        // Bridge the small gap between an expanded parent card and its external disclosure button so hover stays steady.
        let reach = CanvasStyle.disclosureGap + CanvasStyle.disclosureDiameter + CanvasStyle.disclosureHitPadding
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach + 1, height: 2)
        let board = displayedBoard
        return mapLayout.visibleNodes(in: query).last { id in
            guard let placement = mapLayout.nodes[id], !placement.children.isEmpty,
                board.nodes[id]?.children.isEmpty == false
            else { return false }
            let bridge = CGRect(
                x: placement.frame.maxX,
                y: placement.frame.minY,
                width: reach,
                height: placement.frame.height)
            return bridge.contains(point)
        }
    }

    private func disclosureHitTest(_ point: CGPoint) -> UUID? {
        guard camera.scale >= CanvasStyle.textDetailScale else { return nil }
        let reach = CanvasStyle.disclosureGap + CanvasStyle.disclosureMaximumWidth + CanvasStyle.disclosureHitPadding
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach + 1, height: 2)
        let board = displayedBoard
        return mapLayout.visibleNodes(in: query).last { id in
            guard let placement = mapLayout.nodes[id], board.nodes[id]?.children.isEmpty == false else {
                return false
            }
            guard !session.isReadOnly || expandedAncestors.contains(id) else { return false }
            let count = placement.children.isEmpty ? placement.descendantCount : 0
            return CanvasStyle.disclosureHitFrame(for: placement.frame, hiddenCount: count).contains(point)
        }
    }

    private func agentSummaryFrame(for id: UUID) -> CGRect? {
        guard let placement = mapLayout.nodes[id], placement.children.isEmpty,
            let summary = agentSummaries[id]
        else { return nil }
        return CanvasStyle.agentSummaryFrame(
            for: placement.frame, hiddenCount: placement.descendantCount, width: summary.width)
    }

    private func agentSummaryHitTest(_ point: CGPoint) -> UUID? {
        guard agentSummaryReach > 0, camera.scale >= CanvasStyle.textDetailScale else { return nil }
        let reach =
            CanvasStyle.disclosureGap + CanvasStyle.disclosureMaximumWidth
            + CanvasStyle.agentSummaryGap + agentSummaryReach
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach + 1, height: 2)
        return mapLayout.visibleNodes(in: query).last { agentSummaryFrame(for: $0)?.contains(point) == true }
    }

    fileprivate func showAgentSummary(_ id: UUID) {
        guard let summary = agentSummaries[id], let frame = agentSummaryFrame(for: id) else { return }
        if summary.entries.count == 1, let entry = summary.entries.first {
            jumpToTopic(entry.id)
            return
        }
        let menu = NSMenu()
        for entry in summary.entries {
            guard let agent = session.board.nodes[entry.id] else { continue }
            let title = "\(agent.title) — \(entry.state.title)"
            let item = NSMenuItem(title: title, action: #selector(jumpToAgentAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            menu.addItem(item)
        }
        let anchor = viewRect(frame)
        menu.popUp(positioning: nil, at: CGPoint(x: anchor.minX, y: anchor.maxY), in: self)
    }

    @objc private func jumpToAgentAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { jumpToTopic(id) }
    }

    override func keyDown(with event: NSEvent) {
        if let form = nodeFormModel, form.content.kind == .worktree {
            // Nonediting popover controls may leave the canvas as first responder.
            switch event.keyCode {
            case 36, 76:
                if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                    form.submitWorktree()
                }
            case 53:
                closeNodeForm()
            case 48:
                if let popoverWindow = nodePopover?.contentViewController?.view.window {
                    popoverWindow.makeKey()
                    if event.modifierFlags.contains(.shift) {
                        popoverWindow.selectPreviousKeyView(nil)
                    } else {
                        popoverWindow.selectNextKeyView(nil)
                    }
                }
            default:
                super.keyDown(with: event)
            }
            return
        }
        actions?.activateTarget()
        if event.keyCode == 53, pointerGesture?.branch != nil {
            resetPointerGesture()
            render()
            return
        }
        if event.keyCode == 49 {
            isSpaceDown = true
            NSCursor.openHand.set()
            return
        }
        switch event.keyCode {
        case 48: insertNode(asChild: true)
        case 36, 76:
            if selected.count == 1, let id = selected.first, session.board.nodes[id]?.worktreeCreationDraft != nil {
                configureNode(id)
            } else {
                insertNode(asChild: false)
            }
        case 51, 117: deleteSelection()
        case 53:
            if actions?.isFinding == true {
                actions?.closeFind()
            } else if branchFocus != nil {
                endBranchFocus()
            } else {
                focusCanvas()
            }
        case 120: editSelection()
        case 123, 124, 125, 126: navigate(keyCode: event.keyCode)
        default: interpretKeyEvents([event])
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceDown = false
            NSCursor.arrow.set()
        } else {
            super.keyUp(with: event)
        }
    }

    override func resignFirstResponder() -> Bool {
        isSpaceDown = false
        clearHover(rerender: true)
        if pointerGesture?.branch != nil {
            resetPointerGesture()
            render()
        }
        return super.resignFirstResponder()
    }

    override func insertText(_ insertString: Any) {
        guard !session.isReadOnly, selected.count == 1, let id = selected.first,
            session.board.nodes[id]?.content.kind == .text
        else {
            return
        }
        beginEditing(id)
        editor?.selectAll(nil)
        if let text = insertString as? String {
            editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    private func navigate(keyCode: UInt16) {
        let start = selected.count == 1 ? selected.first : mapLayout.orderedIDs.first(where: selected.contains)
        guard let id = start, let node = session.board.nodes[id] else {
            if let first = session.board.roots.first { select(first.id) }
            return
        }
        if selected.count > 1 { select(id) }
        let isCollapsed = node.isCollapsed && !expandedAncestors.contains(id)
        if keyCode == 123 {
            if !node.children.isEmpty && !isCollapsed {
                toggleCollapse()
            } else if let parent = session.board.parents[id] {
                select(parent)
            }
        } else if keyCode == 124 {
            if isCollapsed { toggleCollapse() } else if let child = node.children.first { select(child) }
        } else if let index = mapLayout.orderedIDs.firstIndex(of: id) {
            let target = index + (keyCode == 125 ? 1 : -1)
            if mapLayout.orderedIDs.indices.contains(target) { select(mapLayout.orderedIDs[target]) }
        }
        if let current = selected.first.flatMap({ mapLayout.nodes[$0]?.frame }) { reveal(current) }
    }

    func undoCommand() {
        if let editor = editingTextView {
            editor.undoManager?.undo()
            updateActions()
            return
        }
        workspace?.commitEdits(in: session.id)
        session.undo()
        changed()
    }
    func redoCommand() {
        if let editor = editingTextView {
            editor.undoManager?.redo()
            updateActions()
            return
        }
        workspace?.commitEdits(in: session.id)
        session.redo()
        changed()
    }

    @objc func copy(_ sender: Any?) { copyBranches(to: .general) }

    func copyBranches(to pasteboard: NSPasteboard) {
        guard let forest = session.board.copiedBranches(selected),
            let data = try? JSONEncoder().encode(forest)
        else { return }
        let item = NSPasteboardItem()
        item.setData(data, forType: Self.branchPasteboardType)
        item.setString(forest.textOutline, forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    @objc func paste(_ sender: Any?) { pasteBranches(from: .general) }

    func pasteBranches(from pasteboard: NSPasteboard) {
        guard !session.isReadOnly else { return }
        finishEditing()
        guard selected.count <= 1 else {
            actions?.hint = Self.singleSelectionHint
            return
        }
        let parent = selected.first
        let edit: BoardEdit
        let ids: [UUID]
        if let data = pasteboard.data(forType: Self.branchPasteboardType) {
            do {
                let forest = try JSONDecoder().decode(MindMapBoard.self, from: data).validated()
                let positions =
                    parent == nil ? stackedRootPositions(forest.roots.map(\.id), in: measuredLayout(forest)) : [:]
                (edit, ids) = try session.board.pastingBranches(forest, under: parent, rootPositions: positions)
            } catch BranchPasteError.missingCopiedWorktree {
                actions?.hint = "Copy the Worktree to include its Git Changes card."
                return
            } catch BranchPasteError.incompatibleLocation {
                actions?.hint = "Choose a destination that supports the copied projects and worktrees."
                return
            } catch {
                actions?.hint = "The copied branches could not be read."
                return
            }
        } else {
            guard let text = pasteboard.string(forType: .string), !text.isEmpty,
                let result = session.board.inserting(
                    text: text, parent: parent,
                    position: parent == nil ? nextRootPosition() : .zero)
            else { return }
            edit = result.edit
            ids = [result.id]
        }
        if session.apply(edit, named: "Paste Topics") {
            selected = Set(ids)
            revealAfterLayout = ids.first
        }
        changed()
    }

    override func selectAll(_ sender: Any?) {
        selected = Set(mapLayout.orderedIDs)
        render()
        updateActions()
    }
    @objc private func addResourceAction(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let kind = NodeKind(rawValue: raw) else { return }
        insertResource(kind, at: contextPoint)
    }
    @objc private func deriveAgentAction(_ sender: Any?) { deriveAgent() }
    @objc private func linkWorktreeAction(_ sender: Any?) { insertResource(.worktree, linkWorktree: true) }
    @objc private func toggleWorktreeGitChangesAction(_ sender: Any?) { toggleWorktreeGitChanges() }
    @objc private func chooseExternalGitChangesAction(_ sender: Any?) { chooseExternalGitChanges() }
    @objc private func trackKnownGitDirectoryAction(_ item: NSMenuItem) {
        guard let directory = item.representedObject as? String, let worktreeID = selectedConfiguredWorktree?.id
        else { return }
        Task { await attachExternalGitChanges(directory: directory, under: worktreeID) }
    }
    @objc private func configureResourceAction(_ sender: Any?) {
        if let id = selected.first { configureNode(id) }
    }
    @objc private func showLocationAction(_ sender: Any?) {
        guard let id = selected.first, let node = session.board.nodes[id] else { return }
        let path: String?
        switch node.content {
        case .project(let project): path = project.location?.directory
        case .worktree(let tree): path = tree.location?.directory
        case .agent: path = session.board.context(above: id).worktree?.directory
        case .gitChanges(let topic): path = topic.directory ?? session.board.context(above: id).worktree?.directory
        case .text, .branch: path = nil
        }
        if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }

    @objc private func addChildAction(_ sender: Any?) { insertNode(asChild: true) }
    @objc private func addSiblingAction(_ sender: Any?) { insertNode(asChild: false) }
    @objc private func addRootAction(_ sender: Any?) { insertRoot(at: contextPoint) }
    @objc private func editAction(_ sender: Any?) { editSelection() }
    @objc private func groupAction(_ sender: Any?) { groupSelection() }
    @objc private func deleteAction(_ sender: Any?) { deleteSelection() }
    @objc private func fitContentAction(_ sender: Any?) { fitContent() }
    @objc private func focusBranchAction(_ sender: Any?) {
        if branchFocus?.root == selected.first, branchFocus != nil {
            endBranchFocus()
        } else {
            focusSelectedBranch()
        }
    }
    @objc private func agentSummaryAction(_ sender: Any?) {
        if let id = selected.first { showAgentSummary(id) }
    }
    @objc private func detachAction(_ sender: Any?) {
        guard let id = selected.first, let frame = mapLayout.nodes[id]?.frame else { return }
        session.apply(session.board.moving(id, to: nil, position: frame.origin), named: "Make Root")
        changed()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        finishEditing()
        contextPoint = camera.worldPoint(localPoint(event))
        let node = mapLayout.hitTest(contextPoint).flatMap { session.board.nodes[$0] }
        if let node {
            if !selected.contains(node.id) { select(node.id) }
            window?.makeFirstResponder(self)
        } else {
            selected.removeAll()
            render()
            updateActions()
        }
        let menu = NSMenu()
        func add(
            _ title: String, _ action: Selector, symbol: String, key: String = "",
            modifiers: NSEvent.ModifierFlags = [], resource: NodeKind? = nil,
            state: NSControl.StateValue = .off
        ) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.image = CanvasStyle.contextMenuImage(named: symbol)
            #if compiler(>=6.4)
                if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
            #endif
            item.representedObject = resource?.rawValue
            item.state = state
            item.target = self
            menu.addItem(item)
        }
        func addResource(_ kind: NodeKind) {
            add("Add \(kind.title)", #selector(addResourceAction(_:)), symbol: kind.symbol, resource: kind)
        }

        if node != nil {
            add("Group Under New Topic", #selector(groupAction(_:)), symbol: "rectangle.3.group")
            if selected.count > 1 {
                add("Copy Branches", #selector(copy(_:)), symbol: "doc.on.doc", key: "c", modifiers: .command)
                add("Delete", #selector(deleteAction(_:)), symbol: "trash")
                return menu
            }
        }
        if node == nil {
            add(
                "Add Root", #selector(addRootAction(_:)), symbol: "plus.square", key: "r",
                modifiers: [.command, .shift])
        } else {
            add("Add Child", #selector(addChildAction(_:)), symbol: "arrow.turn.down.right", key: "\t")
            add("Add Sibling", #selector(addSiblingAction(_:)), symbol: "plus", key: "\r")
        }
        if canAddProject { addResource(.project) }
        if canAddWorktree { addResource(.worktree) }
        if canLinkWorktree { add("Link Existing Worktree…", #selector(linkWorktreeAction(_:)), symbol: "link") }
        if canAddExternalGitChanges, let worktreeID = selectedConfiguredWorktree?.id {
            let candidates = workspace?.untrackedKnownGitDirectories(for: worktreeID, in: session.board) ?? []
            if candidates.isEmpty {
                add(
                    "Track Another Repository…", #selector(chooseExternalGitChangesAction(_:)),
                    symbol: NodeKind.gitChanges.symbol)
            } else {
                let submenu = NSMenu()
                for candidate in candidates {
                    let item = NSMenuItem(
                        title: candidate.label, action: #selector(trackKnownGitDirectoryAction(_:)), keyEquivalent: "")
                    item.representedObject = candidate.directory
                    item.target = self
                    submenu.addItem(item)
                }
                submenu.addItem(.separator())
                let choose = NSMenuItem(
                    title: "Choose Folder…", action: #selector(chooseExternalGitChangesAction(_:)), keyEquivalent: "")
                choose.target = self
                submenu.addItem(choose)
                let parentItem = NSMenuItem(title: "Track Another Repository", action: nil, keyEquivalent: "")
                parentItem.image = CanvasStyle.contextMenuImage(named: NodeKind.gitChanges.symbol)
                #if compiler(>=6.4)
                    if #available(macOS 27.0, *) { parentItem.preferredImageVisibility = .visible }
                #endif
                parentItem.submenu = submenu
                menu.addItem(parentItem)
            }
        }
        if let node, node.content.kind == .text, !node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            add(
                "New Agent from Text", #selector(deriveAgentAction(_:)), symbol: NodeKind.agent.symbol, key: "\r",
                modifiers: .command)
        } else {
            addResource(.agent)
        }
        menu.addItem(.separator())
        if let node {
            add(
                branchFocus?.root == node.id ? "Exit Branch Focus" : "Focus on Branch",
                #selector(focusBranchAction(_:)), symbol: "scope")
            if agentSummaries[node.id] != nil {
                add("Show Agents in Branch", #selector(agentSummaryAction(_:)), symbol: NodeKind.agent.symbol)
            }
            let kind = node.content.kind
            let editKey = String(UnicodeScalar(NSEvent.SpecialKey.f2.rawValue)!)
            if kind == .text {
                add("Edit Text", #selector(editAction(_:)), symbol: "pencil", key: editKey)
            } else if node.worktreeCreationDraft != nil {
                add("Edit Worktree Name", #selector(editAction(_:)), symbol: "pencil", key: editKey)
            } else if case .gitChanges(let topic) = node.content {
                add("Open Git Changes", #selector(editAction(_:)), symbol: NodeKind.gitChanges.symbol, key: editKey)
                if (topic.directory ?? session.board.context(above: node.id).worktree?.directory) != nil {
                    add("Show in Finder", #selector(showLocationAction(_:)), symbol: "arrow.up.right.square")
                }
            } else {
                let address = NodeAddress(boardID: session.id, nodeID: node.id)
                let opensTerminal = workspace?.canOpenAgent(at: address) == true
                if opensTerminal {
                    add("Open Terminal", #selector(editAction(_:)), symbol: NodeKind.agent.symbol, key: editKey)
                }
                if kind != .agent || workspace?.agentRuns[address]?.state.isActive != true {
                    add(
                        "Configure \(kind.title)…",
                        #selector(configureResourceAction(_:)),
                        symbol: "gearshape",
                        key: opensTerminal ? "" : editKey)
                }
                if case .worktree(let worktree) = node.content, worktree.location != nil, !session.isReadOnly {
                    add(
                        "Show Git Changes", #selector(toggleWorktreeGitChangesAction(_:)),
                        symbol: NodeKind.gitChanges.symbol, state: worktree.showsGitChanges ? .on : .off)
                }
                if !node.content.isDraft {
                    add("Show in Finder", #selector(showLocationAction(_:)), symbol: "arrow.up.right.square")
                }
            }
            if session.board.parents[node.id] != nil,
                session.board.resourceMoveProblem(for: session.board.resources(in: [node.id]), to: nil) == nil
            {
                add("Make Root", #selector(detachAction(_:)), symbol: "arrow.up.to.line")
            }
            menu.addItem(.separator())
            add("Copy Branch", #selector(copy(_:)), symbol: "doc.on.doc", key: "c", modifiers: .command)
            add(
                "Delete", #selector(deleteAction(_:)), symbol: "trash",
                key: String(UnicodeScalar(NSBackspaceCharacter)!))
        } else {
            add(
                "Fit Content", #selector(fitContentAction(_:)), symbol: "viewfinder", key: "0",
                modifiers: [.command, .shift])
        }
        return menu
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selected.isEmpty }
        if item.action == #selector(selectAll(_:)) { return !mapLayout.nodes.isEmpty }
        if item.action == #selector(fitContentAction(_:)) { return true }
        if item.action == #selector(focusBranchAction(_:)) || item.action == #selector(agentSummaryAction(_:))
            || item.action == #selector(jumpToAgentAction(_:))
        {
            return true
        }
        return !session.isReadOnly
    }

    private func updateAccessibility() {
        let minimumExtent =
            camera.scale < CanvasStyle.textDetailScale ? CanvasStyle.overviewBranchExtent / camera.scale : 0
        let visible = mapLayout.visibleNodes(in: camera.worldRect(bounds), minimumSubtreeExtent: minimumExtent)
        guard
            visible != accessibilityOrder || accessibilityRevision != session.revision
                || accessibilitySelection != selected
        else { return }
        accessibilityOrder = visible
        accessibilityRevision = session.revision
        accessibilitySelection = selected
        let ids = Set(visible)
        for id in Set(accessibilityNodes.keys).subtracting(ids) { accessibilityNodes.removeValue(forKey: id) }
        for id in Set(accessibilityDisclosures.keys).subtracting(ids) {
            accessibilityDisclosures.removeValue(forKey: id)
        }
        for id in Set(accessibilityAgentSummaries.keys).subtracting(ids) {
            accessibilityAgentSummaries.removeValue(forKey: id)
        }
        let board = displayedBoard
        for id in visible {
            guard let node = board.nodes[id] else { continue }
            let element = accessibilityNodes[id] ?? TopicAccessibilityElement(id: id, canvas: self)
            element.setAccessibilityLabel(node.title)
            let roleDescription: String
            switch node.content.kind {
            case .project: roleDescription = "project topic"
            case .gitChanges: roleDescription = "git changes topic"
            default: roleDescription = "mind map topic"
            }
            element.setAccessibilityRoleDescription(roleDescription)
            let isCollapsed = mapLayout.nodes[id]?.children.isEmpty == true && !node.children.isEmpty
            let children =
                isCollapsed
                ? "Collapsed, \(mapLayout.nodes[id]?.descendantCount ?? 0) hidden topics"
                : "\(node.children.count) children"
            let detail = runtimeDetails[id] ?? node.detail
            let paneStatus: String? =
                if id == activePaneNodeID {
                    node.content.kind == .gitChanges ? "Active git changes" : "Active terminal"
                } else {
                    nil
                }
            let agentEditStatus = agentEditedTopics[id] != nil ? "Recently changed by an Agent" : nil
            element.setAccessibilityValue(
                [paneStatus, agentEditStatus, detail, children].compactMap { $0 }.joined(separator: ", "))
            element.setAccessibilitySelected(selected.contains(id))
            element.setAccessibilityEnabled(!session.isReadOnly)
            accessibilityNodes[id] = element
            if !node.children.isEmpty {
                let disclosure =
                    accessibilityDisclosures[id] ?? TopicDisclosureAccessibilityElement(id: id, canvas: self)
                let title = node.title
                disclosure.setAccessibilityLabel(
                    isCollapsed
                        ? "Expand \(title), \(mapLayout.nodes[id]?.descendantCount ?? 0) hidden topics"
                        : "Collapse \(title)")
                disclosure.setAccessibilityEnabled(!session.isReadOnly || expandedAncestors.contains(id))
                accessibilityDisclosures[id] = disclosure
            } else {
                accessibilityDisclosures.removeValue(forKey: id)
            }
            if isCollapsed, let summary = agentSummaries[id] {
                let badge =
                    accessibilityAgentSummaries[id] ?? TopicAgentSummaryAccessibilityElement(id: id, canvas: self)
                badge.setAccessibilityLabel("Agents in \(node.title)")
                badge.setAccessibilityValue(summary.label)
                accessibilityAgentSummaries[id] = badge
            } else {
                accessibilityAgentSummaries.removeValue(forKey: id)
            }
        }
    }

    override func accessibilityChildren() -> [Any]? {
        let elements: [Any] = accessibilityOrder.flatMap { id -> [Any] in
            guard let topic = accessibilityNodes[id] else { return [] }
            if camera.scale >= CanvasStyle.textDetailScale, let disclosure = accessibilityDisclosures[id] {
                if let summary = accessibilityAgentSummaries[id] { return [topic, disclosure, summary] }
                return [topic, disclosure]
            }
            return [topic]
        }
        if let field = worktreeNameField { return elements + [field] }
        return editor.map { elements + [$0] } ?? elements
    }

    fileprivate func accessibilityFrame(for id: UUID) -> CGRect {
        guard let window, let frame = mapLayout.nodes[id]?.frame else { return .zero }
        return window.convertToScreen(convert(viewRect(frame), to: nil))
    }

    fileprivate func accessibilityDisclosureFrame(for id: UUID) -> CGRect {
        guard let window, let placement = mapLayout.nodes[id] else { return .zero }
        let count = placement.children.isEmpty ? placement.descendantCount : 0
        return window.convertToScreen(
            convert(viewRect(CanvasStyle.disclosureFrame(for: placement.frame, hiddenCount: count)), to: nil))
    }

    fileprivate func accessibilityAgentSummaryFrame(for id: UUID) -> CGRect {
        guard let window, let frame = agentSummaryFrame(for: id) else { return .zero }
        return window.convertToScreen(convert(viewRect(frame), to: nil))
    }

    fileprivate func toggleDisclosure(_ id: UUID) {
        selected = [id]
        window?.makeFirstResponder(self)
        toggleCollapse()
    }
}

nonisolated final class TopicAgentSummaryAccessibilityElement: NSAccessibilityElement {
    private let id: UUID
    private weak var canvas: MindMapCanvasView?

    init(id: UUID, canvas: MindMapCanvasView) {
        self.id = id
        self.canvas = canvas
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityParent(canvas)
        setAccessibilityEnabled(true)
        setAccessibilityHelp("Locate an Agent hidden in this branch.")
    }

    override func accessibilityFrame() -> NSRect {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated { owner?.accessibilityAgentSummaryFrame(for: nodeID) ?? .zero }
    }

    override func accessibilityPerformPress() -> Bool {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated {
            owner?.showAgentSummary(nodeID)
            return owner != nil
        }
    }
}

nonisolated final class TopicDisclosureAccessibilityElement: NSAccessibilityElement {
    private let id: UUID
    private weak var canvas: MindMapCanvasView?

    init(id: UUID, canvas: MindMapCanvasView) {
        self.id = id
        self.canvas = canvas
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityParent(canvas)
    }

    override func accessibilityFrame() -> NSRect {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated { owner?.accessibilityDisclosureFrame(for: nodeID) ?? .zero }
    }

    override func accessibilityPerformPress() -> Bool {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated {
            owner?.toggleDisclosure(nodeID)
            return owner != nil
        }
    }
}

nonisolated final class TopicAccessibilityElement: NSAccessibilityElement {
    private let id: UUID
    private weak var canvas: MindMapCanvasView?

    init(id: UUID, canvas: MindMapCanvasView) {
        self.id = id
        self.canvas = canvas
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityParent(canvas)
    }

    override func accessibilityFrame() -> NSRect {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated { owner?.accessibilityFrame(for: nodeID) ?? .zero }
    }
    override func accessibilityPerformPress() -> Bool {
        let owner = canvas
        let nodeID = id
        return MainActor.assumeIsolated {
            owner?.select(nodeID, edit: true)
            return owner != nil
        }
    }
}

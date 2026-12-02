import AppKit
import BlockDocuments
import MindMapCore
import SwiftUI

struct MindMapCanvas: NSViewRepresentable {
    let session: BoardSession
    let workspace: WorkspaceStore
    let actions: EditorActions
    let branchCut: WorkspaceStore.BranchCut?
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
        view.displayBranchCut(branchCut)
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
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        acceptsInput ? super.hitTest(point) : nil
    }
}

enum CanvasAnnotation: Hashable {
    case relationship(UUID)
    case boundary(UUID)

    var id: UUID {
        switch self {
        case .relationship(let id), .boundary(let id): id
        }
    }

    var target: WorkspaceStore.EditTarget {
        switch self {
        case .relationship: .relationship
        case .boundary: .boundary
        }
    }

    var fieldLabel: String {
        switch self {
        case .relationship: "Relationship label"
        case .boundary: "Boundary title"
        }
    }

    var editTitle: String {
        switch self {
        case .relationship: "Edit Relationship Label"
        case .boundary: "Edit Boundary Title"
        }
    }

    func text(in board: MindMapBoard) -> String? {
        switch self {
        case .relationship(let id): board.relationships[id]?.label
        case .boundary(let id): board.boundaries[id]?.title
        }
    }
}

final class MindMapCanvasView: NSView, NSTextViewDelegate, NSTextFieldDelegate, NSUserInterfaceValidations,
    NSPopoverDelegate
{
    private static let branchPasteboardType = NSPasteboard.PasteboardType("com.zeyuyuan.mindmap-ade.branches.v1")
    private static let worktreeNameHint = "Tab uses default · Click away to create"
    private static let singleSelectionHint = "Select one topic for this action."
    private static let connectHint = "Choose a destination topic · Esc to cancel"

    private(set) var session: BoardSession
    private weak var workspace: WorkspaceStore?
    private weak var actions: EditorActions?
    private let layoutService = TextLayoutService()
    private var layoutTask: Task<Void, Never>?
    private var layoutChanges: [UUID: Task<Void, Never>] = [:]
    private var appliedRevision = -1
    private var presentation: LayoutPresentation?
    private var savedLayout: (request: LayoutRequest, layout: MapLayout)?
    private var requestedLayout: LayoutRequest?
    private var expandedAncestors = Set<UUID>()
    private var cutTopics = Set<UUID>()
    private var jumpAfterLayout: UUID?
    private var branchFocus: BranchFocus?
    private var pendingFit = false
    private var mapLayout: MapLayout { presentation?.layout ?? .empty }
    private var renderer: MapRenderer!
    private let nativeHost = NativeNodeHostView()
    private var camera = MapCamera()
    private var hasCamera = false
    private(set) var selected = Set<UUID>() {
        didSet {
            if !selected.isEmpty { selectedAnnotation = nil }
            if selected.count == 2, oldValue.count == 1, let first = oldValue.first, selected.contains(first) {
                firstSelectedTopic = first
            } else if selected.count != 2 || selected != oldValue {
                firstSelectedTopic = nil
            }
        }
    }
    private var firstSelectedTopic: UUID?
    private struct ConnectionDraft {
        let source: UUID
        var pointer: CGPoint?
        var snap: (id: UUID, layout: UUID, revision: Int, route: RelationshipRoute)?
    }
    private var connectionDraft: ConnectionDraft?
    private var selectedAnnotation: CanvasAnnotation?
    var selectedRelationshipID: UUID? {
        if case .relationship(let id) = selectedAnnotation { return id }
        return nil
    }
    var selectedBoundaryID: UUID? {
        if case .boundary(let id) = selectedAnnotation { return id }
        return nil
    }
    private var annotationEditor: (item: CanvasAnnotation, field: NSTextField, token: UUID)?
    private var hoveredNodeID: UUID?
    private var hoveredDisclosureID: UUID?
    private var edit: InlineEdit?
    private var editingID: UUID? { edit?.id }
    private var editor: NSTextView? {
        if let note = edit?.note { return note.textView }
        return edit?.topic?.view
    }
    private var worktreeNameField: NSTextField? { edit?.worktreeField }
    private var pendingWorktreeCreations = Set<NodeAddress>()
    private var editingTextView: NSTextView? {
        editor ?? ((annotationEditor?.field ?? worktreeNameField)?.currentEditor() as? NSTextView)
    }
    private var nodePopover: NSPopover?
    private var markerPanel: MarkerPanel?
    private weak var nodeFormModel: NodeFormModel?
    private var formAddress: NodeAddress?
    private var formLease: UUID?
    private var configureAfterLayout: UUID?
    private var fitTreeAfterLayout: UUID?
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
    private var accessibilityBoundaries: [UUID: BoundaryAccessibilityElement] = [:]
    private var accessibilityRelationships: [UUID: RelationshipAccessibilityElement] = [:]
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
            case note(StickyNoteEditor)
            case worktree(NSTextField)
        }

        let id: UUID
        let token: UUID?
        let generation = UUID()
        let originalText: String
        let input: Input
        var draft: DraftGeometry?
        var draftMarkers: NodeMarkers?

        var topic: TopicEditor? {
            if case .topic(let editor) = input { return editor }
            return nil
        }

        var note: StickyNoteEditor? {
            if case .note(let note) = input { return note }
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
        let markerDecoration = MarkerDecoration()
        var titleSize: CGSize

        init(view: TopicTextView, scroll: NSScrollView, backdrop: TopicEditorBackdrop, frame: CGRect) {
            self.view = view
            self.scroll = scroll
            self.backdrop = backdrop
            provisionalFrame = frame
            titleSize = frame.size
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
            case bend(UUID, CGSize)
        }

        enum Phase {
            case pressed(node: UUID?, selectsOnRelease: Bool, mode: Mode)
            case panning
            case marquee(Set<UUID>)
            case dragging(BranchDrag)
            case bending(UUID, original: CGSize)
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

        var isBending: Bool {
            if case .pressed(_, _, .bend) = phase { return true }
            if case .bending = phase { return true }
            return false
        }

        func bendOffset(from original: CGSize, at world: CGPoint) -> CGSize {
            CGSize(width: original.width + world.x - worldStart.x, height: original.height + world.y - worldStart.y)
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
            for change in layoutChanges.values { change.cancel() }
            layoutChanges.removeAll()
            endConnecting()
            if pointerGesture != nil { resetPointerGesture() }
            closeNodeForm()
            configureAfterLayout = nil
            fitTreeAfterLayout = nil
            revealAfterTerminalResize = nil
            revealAfterLayout = nil
            jumpAfterLayout = nil
            finishEditing(restoringFocus: false)
            selectedAnnotation = nil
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
            accessibilityBoundaries.removeAll()
            accessibilityRelationships.removeAll()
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
                if request.draft == nil {
                    self.savedLayout = (request, result)
                    session.rememberBranchHeights(in: result)
                }
                if topologyChanged { self.refreshAgentSummaries() }
                self.reconcileSelection(in: result)
                self.initializeCameraIfNeeded()
                if topologyChanged, let root = self.branchFocus?.root {
                    if result.nodes[root] != nil {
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
                if let root = self.fitTreeAfterLayout {
                    self.fitTreeAfterLayout = nil
                    if let area = result.nodes[root]?.subtreeBounds,
                        !self.bounds.contains(self.viewRect(area))
                    {
                        self.camera.fit(area, in: self.bounds, padding: self.fitPadding, maximumZoom: self.camera.scale)
                        self.cameraChanged()
                    }
                }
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

    private func reconcileSelection(in layout: MapLayout) {
        guard !selected.isEmpty else { return }
        let visible = selected.filter { layout.nodes[$0] != nil }
        if !visible.isEmpty {
            if visible != selected { selected = visible }
            return
        }
        var nearest = Set<UUID>()
        var visited = Set<UUID>()
        for id in selected {
            var parent = session.board.parents[id]
            while let ancestor = parent, visited.insert(ancestor).inserted {
                if layout.nodes[ancestor] != nil {
                    nearest.insert(ancestor)
                    break
                }
                parent = session.board.parents[ancestor]
            }
        }
        selected = nearest.isEmpty ? Set(session.board.roots.prefix(1).map(\.id)) : nearest
    }

    func prepareForRemoval() {
        endConnecting()
        if pointerGesture != nil { resetPointerGesture() }
        closeNodeForm()
        finishEditing(.keepDraft)
        clearCommittedEditors()
        persistCamera()
        layoutTask?.cancel()
        for change in layoutChanges.values { change.cancel() }
        layoutChanges.removeAll()
        if actions?.canvas === self {
            actions?.canvasHasFocus = false
            actions?.canPastePlainText = false
            actions?.canvas = nil
        }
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
                topic.backdrop.layer?.backgroundColor = topic.view.backgroundColor.cgColor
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
                focusedTopics: branchFocus?.topics, cutTopics: cutTopics, agentSummaries: agentSummaries,
                hoveredNodeID: hoveredNodeID, hoveredDisclosureID: hoveredDisclosureID,
                agentRunStates: agentRunStates, selectedRelationship: selectedRelationshipID,
                selectedBoundary: selectedBoundaryID, revision: session.revision
            )
            if connectionDraft == nil { renderer.showDropTarget(dropIndicator) }
            for (id, preview) in retiringEditors {
                renderer.displayTitleIfNeeded(for: id)
                preview.backdrop.removeFromSuperview()
            }
        }
        if let item = selectedAnnotation,
            item.text(in: session.board) == nil
                || (renderedLayout == layoutRequest && annotationAnchor(item) == nil)
        {
            selectedAnnotation = nil
            if pointerGesture?.isBending == true { resetPointerGesture() }
            finishAnnotationEditing(commit: item.text(in: session.board) != nil, restoringFocus: false)
        }
        updateRelationshipOverlays()
        positionAnnotationEditor()
        updateAccessibility()
        markerPanel?.reposition()
    }

    func displayBranchCut(_ cut: WorkspaceStore.BranchCut?) {
        let topics: Set<UUID> = cut?.boardID == session.id ? cut?.topics ?? [] : []
        guard cutTopics != topics else { return }
        cutTopics = topics
        render()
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
        actions.canPastePlainText = plainTextPasteTarget != nil
        actions.canvasHasFocus = window?.firstResponder === self
        actions.canDuplicate = canDuplicateSelection
        actions.canShowLevels = !session.isReadOnly && session.board.nodes.count > session.board.roots.count
        actions.editableAnnotation = session.isReadOnly ? nil : selectedAnnotation
        actions.canAddBoundary = !session.isReadOnly && session.board.boundaryMembers(for: selected) != nil
        actions.canConnectTopics = (1...2).contains(selected.count) && !selectionContainsNote && !session.isReadOnly
        actions.canEdit = selected.count == 1 && !session.isReadOnly
        actions.selectionContainsNote = selectionContainsNote
        actions.canAddProject = canAddProject
        actions.canAddWorktree = canAddWorktree
        actions.canLinkWorktree = canLinkWorktree
        actions.canToggleWorktreeGitChanges = canToggleWorktreeGitChanges
        actions.worktreeShowsGitChanges = worktreeShowsGitChanges
        actions.canAddExternalGitChanges = canAddExternalGitChanges
        let undoManager = editingTextView?.undoManager
        actions.undoTitle = undoManager?.undoMenuItemTitle ?? session.undoTitle
        actions.redoTitle = undoManager?.redoMenuItemTitle ?? session.redoTitle
        actions.isEditingTopic = editingID != nil || annotationEditor != nil
        actions.canUndo = undoManager?.canUndo ?? session.canUndo
        actions.canRedo = undoManager?.canRedo ?? session.canRedo
        let node = selected.count == 1 ? selected.first.flatMap { session.board.nodes[$0] } : nil
        actions.selectedRootLayout =
            session.isReadOnly ? nil : node.flatMap { session.board.layoutStyle(ofRoot: $0.id) }
        actions.canDelete = (!selected.isEmpty || selectedAnnotation != nil) && !session.isReadOnly
        let siblings = session.isReadOnly ? nil : selectedSiblings
        actions.canPromote = siblings?.parent != nil
        actions.canDemote = siblings?.previous != nil
        actions.canCollapse =
            node?.children.isEmpty == false
            && (!session.isReadOnly || selected.contains(where: expandedAncestors.contains))
        actions.isBranchFocused = branchFocus != nil
        actions.canFocusBranch =
            branchFocus != nil || (node?.content.kind != .note && node.flatMap { mapLayout.nodes[$0.id] } != nil)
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
        if let source = connectionDraft?.source {
            completeConnection(from: source, to: id)
            return
        }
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

    func setTreeLayout(_ style: TreeLayoutStyle) {
        finishEditing()
        guard !session.isReadOnly, selected.count == 1, let id = selected.first, let node = session.board.nodes[id]
        else { return }
        layoutChanges.removeValue(forKey: id)?.cancel()
        guard let previous = session.board.layoutStyle(ofRoot: id), previous != style else { return }
        if style == .bothSides, node.branchLayout == nil, !node.children.isEmpty {
            if renderedLayout == layoutRequest, mapLayout.nodes[id]?.children.isEmpty == false {
                session.rememberBranchHeights(in: mapLayout, including: id)
            } else {
                // A folded root needs one private measurement. Keep its fold state and the UI thread free.
                let expanded = expandedAncestors.union([id])
                let regular = CanvasStyle.font(root: false).fontName
                let branch = CanvasStyle.font(depth: 1).fontName
                let root = CanvasStyle.font(root: true).fontName
                let resource = CanvasStyle.resourceTitleFont.fontName
                layoutChanges[id] = Task { [weak self, session, layoutService] in
                    defer { if !Task.isCancelled { self?.layoutChanges[id] = nil } }
                    while !Task.isCancelled, !session.isReadOnly, session.board.layoutStyle(ofRoot: id) == previous {
                        let revision = session.layoutRevision
                        guard
                            let snapshot = try? await layoutService.layout(
                                board: session.board, regularFont: regular,
                                branchFont: branch, rootFont: root, resourceFont: resource, expandedAncestors: expanded),
                            !Task.isCancelled, let self, self.session === session
                        else { return }
                        if session.layoutRevision != revision { continue }
                        session.rememberBranchHeights(in: snapshot, including: id)
                        self.applyTreeLayout(style, to: id)
                        return
                    }
                }
                return
            }
        }
        applyTreeLayout(style, to: id)
    }

    private func applyTreeLayout(_ style: TreeLayoutStyle, to id: UUID) {
        guard let edit = session.board.settingLayout(style, forRoot: id) else { return }
        if session.apply(edit, named: "Change Tree Layout") {
            if selected == [id] { fitTreeAfterLayout = id }
            changed()
        }
    }

    @objc private func treeLayoutAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = TreeLayoutStyle(rawValue: raw) else { return }
        setTreeLayout(style)
    }

    private func nextRootPosition(alignedAt x: CGFloat? = nil) -> CGPoint {
        let center = camera.worldPoint(CGPoint(x: bounds.midX, y: bounds.midY))
        return CGPoint(x: x ?? center.x, y: max(center.y, placementLayout.bounds.maxY + MapMetrics.rootGap))
    }

    private var selectionContainsNote: Bool {
        selected.contains { session.board.nodes[$0]?.content.kind == .note }
    }

    private func nextNotePosition() -> CGPoint {
        if selected.count == 1, let id = selected.first, session.board.nodes[id]?.content.kind == .note,
            let frame = placementLayout.nodes[id]?.frame, viewRect(frame).intersects(bounds)
        {
            return frame.offsetBy(dx: CanvasStyle.noteCascadeOffset, dy: CanvasStyle.noteCascadeOffset).origin
        }
        let center = camera.worldPoint(CGPoint(x: bounds.midX, y: bounds.midY))
        return CGPoint(x: center.x - MapMetrics.noteSize.width / 2, y: center.y - MapMetrics.noteSize.height / 2)
    }

    private func stackedRootPositions(
        _ ids: [UUID], in layout: MapLayout, startingAt point: CGPoint? = nil, avoiding obstacles: [CGRect] = []
    ) -> [UUID: CGPoint] {
        var next = point ?? nextRootPosition()
        var positions: [UUID: CGPoint] = [:]
        var occupied: ArraySlice<CGRect> = []
        if !obstacles.isEmpty {
            let areas = ids.compactMap { layout.nodes[$0] }
            let left = next.x + (areas.map { $0.subtreeBounds.minX - $0.frame.minX }.min() ?? 0)
            let right = next.x + (areas.map { $0.subtreeBounds.maxX - $0.frame.minX }.max() ?? 0)
            occupied =
                obstacles.filter { $0.maxX > left && $0.minX < right }.sorted { $0.minY < $1.minY }[...]
        }
        for id in ids {
            guard let node = layout.nodes[id] else { continue }
            while let obstacle = occupied.first, obstacle.minY < next.y + node.subtreeBounds.height + MapMetrics.rootGap
            {
                next.y = max(next.y, obstacle.maxY + MapMetrics.rootGap)
                occupied = occupied.dropFirst()
            }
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
        guard session.board.nodes[current]?.content.kind != .note else { return }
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
        let parentPlacement = parent.flatMap { mapLayout.nodes[$0] }
        let side =
            parent.flatMap { session.board.mainBranchSide(result.id, under: $0) } ?? parentPlacement?.side ?? .right
        let frame = CGRect(
            x: parentPlacement.map { side.childX(width: MapMetrics.minimumNodeWidth, of: $0.frame) } ?? position.x,
            y: asChild ? (old?.frame.minY ?? position.y) : position.y,
            width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight
        )
        beginEditing(result.id, provisionalFrame: frame)
    }

    func insertRoot(at point: CGPoint? = nil, asNote: Bool = false) {
        finishEditing()
        guard !session.isReadOnly else { return }
        let position = point ?? (asNote ? nextNotePosition() : nextRootPosition())
        let node = MapNode(content: asNote ? .note : .text)
        guard let result = session.board.inserting(node, parent: nil, position: position) else { return }
        guard session.apply(result.edit, named: asNote ? "Add Sticky Note" : "Add Root") else {
            changed()
            return
        }
        selected = [result.id]
        changed()
        let size =
            asNote
            ? MapMetrics.noteSize : CGSize(width: MapMetrics.minimumNodeWidth, height: MapMetrics.minimumNodeHeight)
        beginEditing(result.id, provisionalFrame: CGRect(origin: position, size: size))
    }

    func deleteSelection(keepingChildren: Bool = false) {
        finishEditing(.keepDraft)
        workspace?.commitEdits(in: session.id)
        if let item = selectedAnnotation, !keepingChildren {
            let removed: Bool
            switch item {
            case .relationship(let id):
                removed = session.apply(session.board.removingRelationship(id), named: "Delete Relationship")
            case .boundary(let id):
                removed = session.apply(session.board.removingBoundary(id), named: "Delete Boundary")
            }
            if removed {
                selectedAnnotation = nil
                changed()
            }
            return
        }
        guard !session.isReadOnly, !selected.isEmpty else { return }
        let first = selected.count == 1 ? selected.first : mapLayout.orderedIDs.first(where: selected.contains)
        let parent = first.flatMap { session.board.parents[$0] }
        let removal: BoardEdit?
        var promoted: UUID?
        if keepingChildren {
            guard selected.count == 1, let id = selected.first, let node = session.board.nodes[id],
                node.content.kind != .note
            else { return }
            do {
                removal = try session.board.deletingTopicKeepingChildren(id) { ids, origin in
                    let existing = self.placementLayout
                    let top = existing.nodes[id]?.subtreeBounds.minY ?? origin.y
                    let occupied = existing.roots.compactMap {
                        $0.id == id ? nil : existing.nodes[$0.id]?.subtreeBounds
                    }
                    // A promoted child uses root typography, even if it was hidden by a fold.
                    guard let forest = self.session.board.copiedBranches(Set(ids)) else { return [:] }
                    return self.stackedRootPositions(
                        ids, in: self.measuredLayout(forest),
                        startingAt: CGPoint(x: origin.x, y: top), avoiding: occupied)
                }
                promoted = node.children.first
            } catch let problem as ResourcePlacementProblem {
                actions?.hint = problem.message
                return
            } catch { return }
        } else {
            removal = session.board.deleting(selected)
        }
        if var edit = removal {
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
            if session.apply(edit, named: keepingChildren ? "Delete Topic Only" : "Delete Topics") {
                let next = promoted ?? parent.flatMap { session.board.nodes[$0]?.id } ?? session.board.roots[0].id
                selected = [next]
                if keepingChildren { revealAfterLayout = next }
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

    func showLevels(_ levels: Int?, inSelection: Bool = false) {
        guard !session.isReadOnly, !inSelection || selected.count == 1 else { return }
        finishEditing()
        let branches = inSelection ? selected : nil
        if let edit = session.board.showingLevels(levels, in: branches) {
            let name =
                inSelection
                ? "Expand Entire Branch" : levels.map { "Show \($0) " + ($0 == 1 ? "Level" : "Levels") } ?? "Expand All"
            guard session.apply(edit, named: name) else {
                changed()
                return
            }
        }
        if !inSelection {
            // A saved fold takes precedence over a temporary search reveal.
            expandedAncestors.removeAll()
            jumpAfterLayout = nil
        }
        if renderedLayout == layoutRequest { reconcileSelection(in: mapLayout) }
        changed(refreshingLayout: true)
    }

    func chooseLevel() {
        guard !session.isReadOnly, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Show Levels"
        alert.informativeText = "Enter the number of visible levels, starting with 1 for roots."
        let field = NSTextField(string: "2")
        field.setAccessibilityLabel("Visible levels")
        field.sizeToFit()
        field.frame.size.width = CanvasStyle.annotationEditorWidth
        let formatter = NumberFormatter()
        formatter.allowsFloats = false
        formatter.minimum = 1
        formatter.maximum = NSNumber(value: MindMapBoard.maximumNodeCount)
        field.formatter = formatter
        alert.accessoryView = field
        alert.addButton(withTitle: "Show")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let originalSession = session
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self, self.session === originalSession,
                let number = formatter.number(from: field.stringValue), number.intValue > 0
            else { return }
            self.showLevels(number.intValue)
        }
    }

    func editSelection() {
        if let item = selectedAnnotation {
            beginAnnotationEditing(item)
        } else if selected.count == 1, let id = selected.first {
            openNode(id)
        }
    }

    func connectTopics() {
        finishEditing()
        guard !session.isReadOnly, (1...2).contains(selected.count), !selectionContainsNote else { return }
        // A marquee selection has no click order. Use the visible tree order in that case.
        let first =
            firstSelectedTopic
            ?? (selected.count == 1 ? selected.first : mapLayout.orderedIDs.first(where: selected.contains))
        guard let source = first, let frame = mapLayout.nodes[source]?.frame else { return }
        if let target = selected.first(where: { $0 != source }) {
            completeConnection(from: source, to: target)
            return
        }
        focusCanvas()
        clearHover()
        connectionDraft = ConnectionDraft(
            source: source, pointer: camera.viewPoint(CGPoint(x: frame.midX, y: frame.midY)))
        actions?.hint = Self.connectHint
        render()
        NSCursor.crosshair.set()
    }

    private func completeConnection(from source: UUID, to target: UUID) {
        guard !session.isReadOnly, source != target, session.board.supportsRelationship(at: source),
            session.board.supportsRelationship(at: target)
        else { return }
        endConnecting()
        if let existing = session.board.relationship(between: source, and: target) {
            selectAnnotation(.relationship(existing.id))
        } else if let result = session.board.connecting(source, to: target),
            session.apply(result.edit, named: "Connect Topics")
        {
            select(target)
            changed()
        }
    }

    private func endConnecting() {
        guard connectionDraft != nil else { return }
        connectionDraft = nil
        if actions?.hint == Self.connectHint { actions?.hint = EditorActions.defaultHint }
        renderer.showConnectionPreview(nil, scale: camera.scale, backing: window?.backingScaleFactor ?? 2)
        renderer.showDropTarget(nil)
        NSCursor.arrow.set()
    }

    private func updateRelationshipOverlays() {
        if let draft = connectionDraft,
            session.isReadOnly || !selected.contains(draft.source)
                || !session.board.supportsRelationship(at: draft.source) || mapLayout.nodes[draft.source] == nil
        {
            endConnecting()
            return
        }
        let backing = window?.backingScaleFactor ?? 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if let draft = connectionDraft { updateConnectionPreview(draft, backing: backing) }
            if let gesture = pointerGesture, case .bending(let id, let original) = gesture.phase {
                let offset = gesture.bendOffset(from: original, at: camera.worldPoint(gesture.last))
                renderer.relationships.previewBend(
                    id, offset: offset, layout: mapLayout, scale: camera.scale, backing: backing)
            }
            let route = selectedRelationshipID.flatMap { renderer.relationships.route(for: $0) }
            renderer.showRelationshipHandle(
                at: session.isReadOnly || annotationEditor != nil ? nil : route.map { camera.viewPoint($0.handle) })
        }
    }

    private func updateConnectionPreview(_ draft: ConnectionDraft, backing: CGFloat) {
        var route: RelationshipRoute?
        var highlight: MapDropIndicator?
        if let pointer = draft.pointer, let source = mapLayout.nodes[draft.source]?.frame {
            let world = camera.worldPoint(pointer)
            if let id = mapLayout.hitTest(world) {
                if id != draft.source, session.board.supportsRelationship(at: id), let target = mapLayout.nodes[id] {
                    if let snap = draft.snap, snap.id == id, snap.layout == mapLayout.snapshotID,
                        snap.revision == session.revision
                    {
                        route = snap.route
                    } else {
                        let arrow = session.board.relationship(between: draft.source, and: id)
                        let new =
                            arrow.flatMap { renderer.relationships.route(for: $0.id) }
                            ?? RelationshipRoute.make(
                                arrow: TopicRelationship(source: draft.source, target: id),
                                from: source, to: target.frame, layout: mapLayout)
                        connectionDraft?.snap = (id, mapLayout.snapshotID, session.revision, new)
                        route = new
                    }
                    let kind = session.board.nodes[id]?.content.kind ?? .text
                    let radius = CanvasStyle.nodeCornerRadius(root: target.depth == 0, kind: kind)
                    highlight = .child(viewRect(target.frame), radius: radius * camera.scale)
                }
            } else {
                route = RelationshipRoute.preview(from: source, to: world)
            }
        }
        if highlight == nil { connectionDraft?.snap = nil }
        renderer.showConnectionPreview(route, scale: camera.scale, backing: backing)
        renderer.showDropTarget(highlight, connecting: true)
    }

    private func selectedHandle(at point: CGPoint) -> RelationshipRoute? {
        guard !session.isReadOnly, annotationEditor == nil, let id = selectedRelationshipID,
            let route = renderer.relationships.route(for: id)
        else { return nil }
        let world = camera.worldPoint(point)
        return hypot(route.handle.x - world.x, route.handle.y - world.y) * camera.scale
            <= CanvasStyle.relationshipHitRadius ? route : nil
    }

    func reverseRelationship() {
        finishEditing()
        guard let id = selectedRelationshipID else { return }
        if session.apply(session.board.reversingRelationship(id), named: "Reverse Relationship") { changed() }
    }

    func addBoundary() {
        finishEditing()
        guard !session.isReadOnly, let result = session.board.addingBoundary(around: selected) else { return }
        if let edit = result.edit {
            guard session.apply(edit, named: "Add Boundary") else { return }
            changed()
        }
        selectAnnotation(.boundary(result.id))
    }

    fileprivate func selectAnnotation(_ item: CanvasAnnotation) {
        guard item.text(in: session.board) != nil else { return }
        selected.removeAll()
        selectedAnnotation = item
        window?.makeFirstResponder(self)
        render()
        updateActions()
    }

    private func annotationHitTest(_ world: CGPoint) -> CanvasAnnotation? {
        if let id = renderer.relationships.hitTest(world, scale: camera.scale, selected: selectedRelationshipID) {
            return .relationship(id)
        }
        return renderer.boundaries.hitTest(world, scale: camera.scale, selected: selectedBoundaryID).map(
            CanvasAnnotation.boundary)
    }

    private func annotationAnchor(_ item: CanvasAnnotation) -> CGRect? {
        switch item {
        case .relationship(let id): renderer.relationships.route(for: id)?.labelFrame
        case .boundary(let id): renderer.boundaries.geometry(for: id)?.titleFrame
        }
    }

    private func beginAnnotationEditing(_ item: CanvasAnnotation) {
        finishEditing()
        guard !session.isReadOnly, annotationAnchor(item) != nil, let workspace else { return }
        let token = workspace.beginEditing(nodeID: item.id, boardID: session.id, target: item.target) { [weak self] in
            self?.finishAnnotationEditing(commit: true, restoringFocus: false)
        }
        guard let text = item.text(in: session.board) else {
            workspace.endEditing(nodeID: item.id, boardID: session.id, token: token, target: item.target)
            return
        }
        let field = NSTextField(string: text)
        field.placeholderString = item.fieldLabel
        field.setAccessibilityLabel(item.fieldLabel)
        field.usesSingleLineMode = true
        field.controlSize = .small
        field.alignment = item.target == .boundary ? .left : .center
        field.delegate = self
        annotationEditor = (item, field, token)
        nativeHost.addSubview(field)
        updateRelationshipOverlays()
        positionAnnotationEditor()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        updateActions()
    }

    private func positionAnnotationEditor() {
        guard let editor = annotationEditor, let frame = annotationAnchor(editor.item) else { return }
        let anchor = viewRect(frame)
        let inset = CanvasStyle.relationshipLabelGap
        let width = min(CanvasStyle.annotationEditorWidth, max(1, bounds.width - 2 * inset))
        let height = editor.field.intrinsicContentSize.height
        let x = editor.item.target == .boundary ? anchor.minX : anchor.midX - width / 2
        editor.field.frame = CGRect(
            x: min(max(inset, x), bounds.maxX - width - inset),
            y: min(max(inset, anchor.midY - height / 2), bounds.maxY - height - inset),
            width: width, height: height)
    }

    private func finishAnnotationEditing(commit: Bool, restoringFocus: Bool) {
        guard let editor = annotationEditor else { return }
        let text = (editor.field.currentEditor() as? NSTextView)?.string ?? editor.field.stringValue
        annotationEditor = nil
        editor.field.delegate = nil
        workspace?.endEditing(
            nodeID: editor.item.id, boardID: session.id, token: editor.token, target: editor.item.target)
        editor.field.removeFromSuperview()
        updateRelationshipOverlays()
        if restoringFocus { focusCanvas() }
        if commit,
            session.apply(
                editor.item.target.labelEdit(on: session.board, id: editor.item.id, text: text),
                named: editor.item.editTitle)
        {
            changed()
        } else {
            updateActions()
        }
    }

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
        if !node.content.kind.isResource {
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
            let node = session.board.nodes[id], node.content.kind.isResource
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
        markerPanel?.close()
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
        guard !session.isReadOnly, kind.isResource, kind != .gitChanges, kind != .project || canAddProject,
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
            editor?.hasMarkedText() != true
        {
            if let edit, session.board.nodes[edit.id]?.content.kind == .note {
                finishEditing(.submit)
                return true
            }
            if actions?.canDeriveAgent == true {
                deriveAgent()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func groupSelection() {
        finishEditing()
        guard !session.isReadOnly, !selected.isEmpty, !selectionContainsNote else { return }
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
        guard let first = ids.first, !selectionContainsNote else { return nil }
        let parent = board.parents[first]
        guard ids.allSatisfy({ board.parents[$0] == parent }) else { return nil }
        let siblings =
            parent.flatMap { board.siblingsOnBranchSide(of: first, under: $0) }
            ?? board.roots.map(\.id).filter { board.nodes[$0]?.content.kind != .note }
        guard let index = siblings.firstIndex(of: first) else { return nil }
        if let parent, let side = board.mainBranchSide(first, under: parent),
            !ids.allSatisfy({ board.mainBranchSide($0, under: parent) == side })
        {
            return (ids, parent, nil)
        }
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
                positions: grandparent == nil ? stackedRootPositions(ids, in: placementLayout) : [:],
                on: grandparent.flatMap { board.mainBranchSide(parent, under: $0) })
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
        guard selected.count == 1, let id = selected.first, !session.isReadOnly, !selectionContainsNote else { return }
        let parent = session.board.parents[id]
        let siblings =
            parent.flatMap { session.board.siblingsOnBranchSide(of: id, under: $0) }
            ?? session.board.roots.map(\.id).filter { session.board.nodes[$0]?.content.kind != .note }
        guard let current = siblings.firstIndex(of: id), siblings.indices.contains(current + offset) else { return }
        if parent == nil {
            var roots = session.board.roots
            guard let from = roots.firstIndex(where: { $0.id == id }),
                let to = roots.firstIndex(where: { $0.id == siblings[current + offset] })
            else { return }
            let position = roots[from].position
            roots[from].position = roots[to].position
            roots[to].position = position
            roots.swapAt(from, to)
            session.apply(BoardEdit(roots: roots), named: "Reorder Root")
        } else if let parent,
            let index = session.board.nodes[parent]?.children.firstIndex(of: siblings[current + offset])
        {
            session.apply(session.board.moving(id, to: parent, at: index), named: "Reorder Branch")
        }
        changed()
    }

    private func beginEditing(_ id: UUID, provisionalFrame: CGRect? = nil, fromPointer: Bool = false) {
        finishEditing()
        pendingFit = false
        guard !session.isReadOnly, session.board.nodes[id]?.content.kind.isResource == false,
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
        if node.content.kind == .note {
            let note = StickyNoteEditor(document: node.editableDocument, frame: frame)
            note.alphaValue = hasPlacement ? 1 : 0
            note.textView.delegate = self
            note.onToggleSize = { [weak self] in self?.toggleNoteSize() }
            edit = InlineEdit(id: id, token: token, originalText: node.text, input: .note(note))
            clearHover()
            nativeHost.addSubview(note)
            positionEditor()
            window?.makeFirstResponder(note.textView)
            let caret = fromPointer ? 0 : (note.textView.textStorage?.length ?? 0)
            note.textView.setSelectedRange(NSRange(location: caret, length: 0))
            if fromPointer { note.scroll.contentView.scroll(to: .zero) }
            actions?.hint = "Type / for blocks · ⌘↩ to finish"
            render()
            updateActions()
            return
        }
        let depth = topicDepth(of: id)
        let text = TopicTextView(usingTextLayoutManager: true)
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.lineFragmentPadding = 0
        text.textContainerInset = NSSize(width: MapMetrics.horizontalPadding, height: MapMetrics.verticalPadding)
        text.drawsBackground = false
        text.backgroundColor = CanvasStyle.cardBackgroundColor
        text.textColor = .labelColor
        text.insertionPointColor = .controlAccentColor
        text.font = CanvasStyle.font(depth: depth, kind: node.content.kind)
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
            backdrop.layer?.backgroundColor = text.backgroundColor.cgColor
            backdrop.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
        backdrop.layer?.cornerRadius = CanvasStyle.nodeCornerRadius(root: depth == 0, kind: node.content.kind)
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        backdrop.addSubview(scroll)
        clearHover()
        edit = InlineEdit(
            id: id, token: token, originalText: node.text,
            input: .topic(TopicEditor(view: text, scroll: scroll, backdrop: backdrop, frame: frame)))
        connectMarkerCommands(text, id: id)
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
        var visible = frame
        visible.size.height = min(frame.height, max(1, (bounds.height - 2 * fitPadding) / camera.scale))
        reveal(visible)
    }

    private func connectMarkerCommands(_ view: TopicTextView, id: UUID) {
        view.commandProvider = { [weak self, weak view] in
            guard let self, self.edit?.id == id, let view else { return [] }
            let markers =
                NodePriority.allCases.map(NodeMarker.priority) + self.session.board.availableTags.map(NodeMarker.tag)
            return markers.map { marker in
                let aliases: [String] =
                    switch marker {
                    case .priority(let p): [p.rawValue]
                    case .tag(let t): t.aliases
                    case .icon: []
                    }
                return InlineTextCommand(
                    title: marker.label, aliases: aliases,
                    image: {
                        MarkerArtwork.image(
                            marker,
                            size: CGSize(width: MarkerGeometry.pickerGlyph, height: MarkerGeometry.pickerGlyph))
                    }, continuesReturn: true
                ) { [weak self, weak view] range in
                    guard let self, let view, self.edit?.id == id,
                        var markers = self.edit?.draftMarkers ?? self.session.board.nodes[id]?.markers
                    else { return }
                    markers.set(marker, enabled: true)
                    view.replaceCommand(range) { self.changeDraftMarkers(markers, id: id, in: view) }
                }
            }
        }
    }

    private func changeDraftMarkers(_ markers: NodeMarkers, id: UUID, in view: CommandTextView) {
        guard let edit, edit.id == id, let previous = edit.draftMarkers ?? session.board.nodes[id]?.markers,
            previous != markers
        else { return }
        view.undoManager?.registerUndo(withTarget: self) { [weak view] owner in
            if let view { owner.changeDraftMarkers(previous, id: id, in: view) }
        }
        self.edit?.draftMarkers = markers
        if let token = edit.token { workspace?.rememberMarkers(markers, nodeID: id, boardID: session.id, token: token) }
        updateDraftSize()
        positionEditor()
    }

    private func updateDraftSize() {
        guard let edit, let topic = edit.topic, let markers = edit.draftMarkers ?? session.board.nodes[edit.id]?.markers
        else { return }
        let draft = NSAttributedString(
            string: topic.view.string, attributes: [.font: topic.view.font ?? CanvasStyle.font(root: false)])
        let text = TextLayoutService.topicSize(for: draft)
        let size = MarkerGeometry.size(text, markers: markers, kind: .text)
        topic.titleSize = CGSize(width: size.width, height: text.height)
        let savedSize = savedLayout?.layout.nodes[edit.id]?.frame.size ?? topic.provisionalFrame.size
        let geometry = size == savedSize ? nil : DraftGeometry(id: edit.id, editID: edit.generation, size: size)
        if edit.draft != geometry {
            self.edit?.draft = geometry
            requestLayout()
        }
    }

    private func toggleNoteSize() {
        guard let note = edit?.note else { return }
        note.expanded.toggle()
        positionEditor()
        window?.makeFirstResponder(note.textView)
        note.textView.scrollRangeToVisible(note.textView.selectedRange())
    }

    private func positionEditor() {
        if let edit, let note = edit.note {
            let placement = mapLayout.nodes[edit.id]
            let world = placement?.frame ?? note.provisionalFrame
            if placement != nil && note.alphaValue == 0 {
                note.alphaValue = 1
                revealForEditing(world)
            }
            if note.expanded {
                let margin = CanvasStyle.expandedNoteMargin
                let width = min(CanvasStyle.expandedNoteSize.width, max(1, bounds.width - 2 * margin))
                let availableHeight = max(1, bounds.height - margin - CanvasStyle.expandedNoteBottomInset)
                let height = min(CanvasStyle.expandedNoteSize.height, availableHeight)
                note.frame = CGRect(
                    x: bounds.midX - width / 2, y: margin + (availableHeight - height) / 2, width: width, height: height
                )
                note.bounds = CGRect(origin: .zero, size: note.frame.size)
            } else {
                note.frame = viewRect(world)
                note.bounds = CGRect(origin: .zero, size: world.size)
            }
            note.layer?.borderWidth = CanvasStyle.selectedBorderWidth / (note.expanded ? 1 : max(camera.scale, 0.5))
            note.layoutSubtreeIfNeeded()
            return
        }
        if let field = worktreeNameField, let id = editingID, let placement = mapLayout.nodes[id] {
            let scale = camera.scale
            let frame = viewRect(placement.frame)
            let padding = MapMetrics.horizontalPadding * scale
            let markers = session.board.nodes[id]?.markers ?? NodeMarkers()
            let titleInset = MarkerGeometry.leadingInset(markers, kind: .worktree) + MapMetrics.resourceIconInset
            let titleX = frame.minX + padding + titleInset * scale
            let footer = MarkerGeometry.layoutTags(markers.tags, cardWidth: placement.frame.width)
            let titleHeight =
                frame.height - (footer + MapMetrics.resourceDetailHeight + MapMetrics.verticalPadding * 2) * scale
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
        let markers = edit.draftMarkers ?? session.board.nodes[edit.id]?.markers ?? NodeMarkers()
        let contentHeight = max(
            1, worldFrame.height - MarkerGeometry.layoutTags(markers.tags, cardWidth: worldFrame.width))
        let availableWidth = max(bounds.width - fitPadding * 2, MapMetrics.minimumNodeWidth)
        let availableHeight = max(
            CanvasStyle.editorMinimumHeight, min(bounds.height - fitPadding * 2, CanvasStyle.editorMaximumHeight))
        var editingScale = camera.scale
        if worldFrame.width * editingScale > availableWidth {
            editingScale =
                availableWidth
                / max(
                    worldFrame.width, MapMetrics.maximumTextWidth + inset.width + MapMetrics.cappedTextTrailingPadding)
        }
        if contentHeight * editingScale > availableHeight {
            editingScale = availableHeight / max(contentHeight, MapMetrics.maximumTextHeight + inset.height * 2)
        }
        if editingScale < camera.scale {
            camera.zoom(to: editingScale, around: camera.viewPoint(worldFrame.origin))
            cameraChanged()
            return
        }
        // Lay out at the final wrapping width, but clip to the space the tree has already assigned.
        let leading = MarkerGeometry.leadingInset(markers, kind: .text)
        let textWidth = max(
            1,
            topic.titleSize.width - leading - inset.width - MapMetrics.textTrailingPadding(at: topic.titleSize.height))
        let textSize = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        if editor.textContainer?.size != textSize { editor.textContainer?.size = textSize }
        let content = editor.measureContent()
        let needsScrolling = content.height + inset.height * 2 > contentHeight
        backdrop.frame = viewRect(worldFrame)
        backdrop.bounds = CGRect(origin: .zero, size: worldFrame.size)
        backdrop.layer?.borderWidth = CanvasStyle.selectedBorderWidth / max(editingScale, 0.5)
        scroll.hasVerticalScroller = needsScrolling
        scroll.frame = CGRect(
            x: leading, y: 0, width: max(1, worldFrame.width - leading), height: contentHeight)
        if let layer = backdrop.layer {
            topic.markerDecoration.update(
                in: layer, markers: markers, size: worldFrame.size, kind: .text,
                scale: (window?.backingScaleFactor ?? 2) * max(1, ceil(editingScale)))
        }
        scroll.tile()
        let documentWidth = max(scroll.contentSize.width, inset.width + textWidth)
        if editor.frame.width != documentWidth {
            editor.setFrameSize(CGSize(width: documentWidth, height: editor.frame.height))
        }
        if editor.positionContent(
            using: content, in: scroll.contentSize.height, topicHeight: contentHeight,
            padding: inset.height)
        {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if needsScrolling || documentWidth > scroll.contentSize.width {
            editor.scrollRangeToVisible(editor.selectedRange())
        }
        if placement != nil {
            var visible = worldFrame
            if worldFrame.height * editingScale > availableHeight { visible.size.height = contentHeight }
            reveal(visible)
        }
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
        finishAnnotationEditing(commit: completion != .cancel, restoringFocus: restoringFocus)
        guard !finishingEdit, let edit else { return }
        finishingEdit = true
        let id = edit.id
        let commit = completion != .cancel
        let field = worktreeNameField
        let textView = editor
        let backdrop = edit.topic?.backdrop
        let text = edit.topic?.view.string ?? field?.stringValue ?? edit.originalText
        editor?.delegate = nil
        field?.delegate = nil
        self.edit = nil
        field?.removeFromSuperview()
        if let token = edit.token { workspace?.endEditing(nodeID: id, boardID: session.id, token: token) }
        var keepsBackdrop = false
        if let model = session.board.nodes[id], field == nil {
            var next = model
            var action = "Edit Text"
            if let note = edit.note {
                action = "Edit Sticky Note"
                let document = note.textView.document
                if document != note.original { next = next.withDocument(document) }
                note.removeFromSuperview()
            } else if text != edit.originalText {
                next.text = text
            }
            var uses: [NodeMarker] = []
            if let markers = edit.draftMarkers {
                next.markers = markers
                if let p = markers.priority, p != model.markers.priority { uses.append(.priority(p)) }
                uses += markers.tags.filter { !model.markers.tags.contains($0) }.map(NodeMarker.tag)
            }
            if commit, next != model {
                let applied = session.apply(
                    BoardEdit(nodes: [NodeReplacement(id: id, node: next)]), named: action, usedMarkers: uses)
                keepsBackdrop = applied && edit.topic != nil && renderedLayout?.revision != session.layoutRevision
            }
        } else if commit, field != nil, text != edit.originalText, let node = session.board.nodes[id] {
            let address = NodeAddress(boardID: session.id, nodeID: id)
            workspace?.updateDraft(at: address, content: node.applyingInlineText(text).content)
            if renderedLayout?.revision != session.layoutRevision { revealAfterLayout = id }
        } else {
            edit.note?.removeFromSuperview()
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
        if let view = source as? DocumentTextView, let edit {
            if let token = edit.token, !view.hasMarkedText() {
                workspace?.rememberDocumentDraft(nodeID: edit.id, boardID: session.id, token: token) { view.document }
            }
            updateActions()
            return
        }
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
        guard let edit, textView === editor, !textView.hasMarkedText() else { return false }
        let isNote = session.board.nodes[edit.id]?.content.kind == .note
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty != false,
                (textView as? CommandTextView)?.accept(enter: true) == false
            {
                return true
            }
            if isNote { return false }
            if NSApp.currentEvent?.modifierFlags.intersection([.option, .shift]).isEmpty == false { return false }
            finishEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if edit.note?.expanded == true {
                toggleNoteSize()
                return true
            }
            finishEditing(.cancel)
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) {
            if isNote { return false }
            finishEditing()
            insertNode(asChild: true)
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        if let editor = annotationEditor, notification.object as? NSTextField === editor.field {
            if let text = editor.field.currentEditor() as? NSTextView, !text.hasMarkedText() {
                workspace?.rememberDraft(
                    text.string, nodeID: editor.item.id, boardID: session.id, token: editor.token,
                    target: editor.item.target)
            }
            updateActions()
            return
        }
        guard let field = notification.object as? NSTextField, field === worktreeNameField,
            let edit, let token = edit.token, editingTextView?.hasMarkedText() != true
        else { return }
        workspace?.rememberDraft(
            editingTextView?.string ?? field.stringValue, nodeID: edit.id, boardID: session.id, token: token)
        actions?.hint = Self.worktreeNameHint
        updateActions()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let editor = annotationEditor, notification.object as? NSTextField === editor.field {
            finishAnnotationEditing(commit: true, restoringFocus: false)
            return
        }
        guard let field = notification.object as? NSTextField, field === worktreeNameField else { return }
        finishEditing(restoringFocus: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if control === annotationEditor?.field, !textView.hasMarkedText() {
            switch command {
            case #selector(NSResponder.cancelOperation(_:)):
                finishAnnotationEditing(commit: false, restoringFocus: true)
            case #selector(NSResponder.insertNewline(_:)): finishAnnotationEditing(commit: true, restoringFocus: true)
            default: return false
            }
            return true
        }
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
                if refocusOnFailure, self.selected == [id], self.nodePopover == nil, self.markerPanel == nil,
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
        let content =
            branchFocus.flatMap { mapLayout.nodes[$0.root]?.subtreeBounds }
            ?? mapLayout.bounds.union(renderer.relationships.bounds).union(renderer.boundaries.bounds)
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
        endConnecting()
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
        if connectionDraft != nil { connectionDraft?.pointer = localPoint(event) }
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
        if connectionDraft != nil { connectionDraft?.pointer = localPoint(event) }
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
        let id = mapLayout.hitTest(world).flatMap { session.board.nodes[$0]?.id }
        if let draft = connectionDraft, event.buttonNumber == 0, !isSpaceDown {
            if let id {
                completeConnection(from: draft.source, to: id)
            } else {
                endConnecting()
            }
            return
        }
        if plainClick, let route = selectedHandle(at: point), let arrow = selectedRelationshipID {
            if event.clickCount == 2 {
                beginAnnotationEditing(.relationship(arrow))
            } else {
                let offset = CGSize(width: route.handle.x - route.baseline.x, height: route.handle.y - route.baseline.y)
                pointerGesture = PointerGesture(
                    start: point, worldStart: world, last: point,
                    phase: .pressed(node: nil, selectsOnRelease: false, mode: .bend(arrow, offset)))
                NSCursor.closedHand.set()
            }
            return
        }
        let hitsPaper = id.flatMap { session.board.nodes[$0]?.content.kind } == .note
        if plainClick, !hitsPaper, let id = agentSummaryHitTest(world) {
            showAgentSummary(id)
            return
        }
        if plainClick, !hitsPaper, let id = disclosureHitTest(world) {
            selected = [id]
            toggleCollapse()
            return
        }
        if plainClick, id == nil, let item = annotationHitTest(world) {
            selectAnnotation(item)
            if event.clickCount == 2 { beginAnnotationEditing(item) }
            return
        }
        if plainClick, !hitsPaper, !session.isReadOnly, camera.scale >= CanvasStyle.textDetailScale,
            let id, let node = session.board.nodes[id], !node.markers.isEmpty, let frame = mapLayout.nodes[id]?.frame
        {
            let point = CGPoint(x: world.x - frame.minX, y: world.y - frame.minY)
            let kind = node.content.kind
            let layout = MarkerGeometry.Layout(node.markers, size: frame.size, kind: kind)
            if let piece = layout.pieces.first(where: { $0.rect.contains(point) }) {
                select(id)
                showMarkers(piece.marker.category, anchorID: id, direct: true)
                return
            }
        }
        if plainClick, hitsPaper, !session.isReadOnly, let id, let frame = mapLayout.nodes[id]?.frame,
            world.y >= frame.minY + CanvasStyle.noteHeaderHeight
        {
            beginEditing(id, fromPointer: true)
            if let note = edit?.note {
                // Zoom-to-edit can move the card. Keep the first click on its original text position.
                let local = CGPoint(x: world.x - frame.minX, y: world.y - frame.minY)
                let location = note.convert(local, to: nil)
                let input = NSEvent.mouseEvent(
                    with: .leftMouseDown, location: location, modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                    eventNumber: event.eventNumber,
                    clickCount: event.clickCount, pressure: event.pressure)
                note.textView.mouseDown(with: input ?? event)
            }
            return
        }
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
        if let view = edit?.note?.textView, view.isDraggingHandle {
            view.mouseDragged(with: event)
            return
        }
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
            if connectionDraft != nil { connectionDraft?.pointer = point }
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
        case .bending:
            updateRelationshipOverlays()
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
            guard let drag = BranchDrag(selection: selected, board: session.board, layout: mapLayout) else {
                return .ignored
            }
            return .dragging(drag)
        case .bend(let id, let original):
            return .bending(id, original: original)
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
        case .mainBranch(_, let side, _, _):
            hint = side == .left ? "Release to move to the left side" : "Release to move to the right side"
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
        case .mainBranch(_, _, _, let line):
            return .sibling(viewRect(line))
        case .child(let id):
            return mapLayout.nodes[id].map {
                let kind = session.board.nodes[id]?.content.kind ?? .text
                let radius = CanvasStyle.nodeCornerRadius(root: $0.depth == 0, kind: kind)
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
        if let view = edit?.note?.textView, view.isDraggingHandle {
            view.mouseUp(with: event)
            return
        }
        if connectionDraft != nil, pointerGesture == nil { return }
        defer {
            resetPointerGesture()
            render()
            updateActions()
        }
        if let gesture = pointerGesture, case .bending(let id, let original) = gesture.phase {
            let offset = gesture.bendOffset(from: original, at: camera.worldPoint(localPoint(event)))
            if offset != original,
                session.apply(session.board.bendingRelationship(id, to: offset), named: "Bend Relationship")
            {
                changed()
            }
            return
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
                    selectedAnnotation = nil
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
        if case .invalid(let problem) = drag.target {
            if let problem { actions?.hint = problem.message }
            return
        }
        let action = drag.noteIDs == drag.ids ? "Move Sticky Note" : "Move Branch"
        if session.apply(drag.dropEdit(in: session.board, positions: positions), named: action) {
            actions?.hint = EditorActions.defaultHint
        }
        changed()
    }

    private func isUnmodifiedLeftButton(_ event: NSEvent) -> Bool {
        event.buttonNumber == 0 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    override func mouseMoved(with event: NSEvent) {
        let local = localPoint(event)
        let point = camera.worldPoint(local)
        if connectionDraft != nil {
            connectionDraft?.pointer = local
            updateRelationshipOverlays()
            if isSpaceDown {
                NSCursor.openHand.set()
            } else if connectionDraft?.snap != nil {
                NSCursor.pointingHand.set()
            } else if mapLayout.hitTest(point) != nil {
                NSCursor.operationNotAllowed.set()
            } else {
                NSCursor.crosshair.set()
            }
            return
        }
        if !isSpaceDown, selectedHandle(at: local) != nil {
            clearHover(rerender: true)
            NSCursor.openHand.set()
            return
        }
        let topic = hoverNodeHitTest(point)
        let hitsPaper = topic.flatMap { displayedBoard.nodes[$0]?.content.kind } == .note
        let disclosure = hitsPaper ? nil : disclosureHitTest(point)
        let summary = hitsPaper ? nil : agentSummaryHitTest(point)
        let hovered = disclosure ?? topic
        if hoveredNodeID != hovered || hoveredDisclosureID != disclosure {
            hoveredNodeID = hovered
            hoveredDisclosureID = disclosure
            render()
        }
        if isSpaceDown {
            NSCursor.openHand.set()
        } else if summary != nil || disclosure != nil
            || (topic == nil
                && annotationHitTest(point) != nil)
        {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if connectionDraft != nil {
            connectionDraft?.pointer = nil
            updateRelationshipOverlays()
        }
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
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach * 2 + 1, height: 2)
        let board = displayedBoard
        return mapLayout.visibleNodes(in: query).last { id in
            guard let placement = mapLayout.nodes[id], !placement.children.isEmpty,
                board.nodes[id]?.children.isEmpty == false
            else { return false }
            let bridge = CGRect(
                x: placement.side == .left ? placement.frame.minX - reach : placement.frame.maxX,
                y: placement.frame.minY,
                width: reach,
                height: placement.frame.height)
            return bridge.contains(point)
        }
    }

    private func disclosureHitTest(_ point: CGPoint) -> UUID? {
        guard camera.scale >= CanvasStyle.textDetailScale else { return nil }
        let reach = CanvasStyle.disclosureGap + CanvasStyle.disclosureMaximumWidth + CanvasStyle.disclosureHitPadding
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach * 2 + 1, height: 2)
        let board = displayedBoard
        return mapLayout.visibleNodes(in: query).last { id in
            guard let placement = mapLayout.nodes[id], board.nodes[id]?.children.isEmpty == false else {
                return false
            }
            guard !session.isReadOnly || expandedAncestors.contains(id) else { return false }
            let count = placement.children.isEmpty ? placement.descendantCount : 0
            return CanvasStyle.disclosureHitFrame(for: placement.frame, hiddenCount: count, side: placement.side)
                .contains(point)
        }
    }

    private func agentSummaryFrame(for id: UUID) -> CGRect? {
        guard let placement = mapLayout.nodes[id], placement.children.isEmpty,
            let summary = agentSummaries[id]
        else { return nil }
        return CanvasStyle.agentSummaryFrame(
            for: placement.frame, hiddenCount: placement.descendantCount, width: summary.width, side: placement.side)
    }

    private func agentSummaryHitTest(_ point: CGPoint) -> UUID? {
        guard agentSummaryReach > 0, camera.scale >= CanvasStyle.textDetailScale else { return nil }
        let reach =
            CanvasStyle.disclosureGap + CanvasStyle.disclosureMaximumWidth
            + CanvasStyle.agentSummaryGap + agentSummaryReach
        let query = CGRect(x: point.x - reach, y: point.y - 1, width: reach * 2 + 1, height: 2)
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
        if let draft = connectionDraft, event.keyCode != 49 {
            switch event.keyCode {
            case 53: endConnecting()
            case 36, 76:
                if let target = draft.snap?.id { completeConnection(from: draft.source, to: target) }
            case 123...126:
                let ids = mapLayout.orderedIDs.filter { session.board.supportsRelationship(at: $0) }
                let forward = event.keyCode == 124 || event.keyCode == 125
                if ids.count > 1, var index = ids.firstIndex(of: draft.snap?.id ?? draft.source) {
                    repeat {
                        index = (index + (forward ? 1 : -1) + ids.count) % ids.count
                    } while ids[index] == draft.source
                    if let frame = mapLayout.nodes[ids[index]]?.frame {
                        reveal(frame)
                        connectionDraft?.pointer = camera.viewPoint(CGPoint(x: frame.midX, y: frame.midY))
                        updateRelationshipOverlays()
                    }
                }
            default: break
            }
            return
        }
        if event.keyCode == 53, pointerGesture?.branch != nil || pointerGesture?.isBending == true {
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
            if let item = selectedAnnotation {
                beginAnnotationEditing(item)
            } else if selected.count == 1, let id = selected.first,
                session.board.nodes[id]?.worktreeCreationDraft != nil
            {
                configureNode(id)
            } else {
                insertNode(asChild: false)
            }
        case 51, 117:
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            deleteSelection(keepingChildren: modifiers == .option)
        case 53:
            if workspace?.branchCut != nil {
                workspace?.cancelBranchCut()
                displayBranchCut(nil)
                actions?.hint = EditorActions.defaultHint
            } else if selectedAnnotation != nil {
                selectedAnnotation = nil
                render()
                updateActions()
            } else if actions?.isFinding == true {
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

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if actions?.canvas === self {
            actions?.canvasHasFocus = true
            actions?.canPastePlainText = acceptsPlainTextPaste
        }
        return true
    }

    override func resignFirstResponder() -> Bool {
        isSpaceDown = false
        endConnecting()
        clearHover(rerender: true)
        if pointerGesture?.branch != nil || pointerGesture?.isBending == true {
            resetPointerGesture()
            render()
        }
        guard super.resignFirstResponder() else { return false }
        if actions?.canvas === self {
            actions?.canvasHasFocus = false
            actions?.canPastePlainText = false
        }
        return true
    }

    override func insertText(_ insertString: Any) {
        guard !session.isReadOnly, selected.count == 1, let id = selected.first,
            session.board.nodes[id]?.content.kind.isResource == false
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
        let placement = mapLayout.nodes[id]
        if keyCode == 123 || keyCode == 124 {
            let direction: BranchSide = keyCode == 123 ? .left : .right
            if placement?.isTwoSidedRoot == true {
                if let child = node.children.first(where: { node.branchLayout?.sides[$0] == direction }) {
                    if isCollapsed { toggleCollapse() } else { select(child) }
                }
            } else if direction == (placement?.side ?? .right) {
                if isCollapsed { toggleCollapse() } else if let child = node.children.first { select(child) }
            } else if !node.children.isEmpty && !isCollapsed {
                toggleCollapse()
            } else if let parent = session.board.parents[id] {
                select(parent)
            }
        } else if let index = mapLayout.orderedIDs.firstIndex(of: id) {
            let step = keyCode == 125 ? 1 : -1
            let column = placement.flatMap {
                mapLayout.nodes[$0.rootID]?.isTwoSidedRoot == true && $0.depth > 0 ? $0 : nil
            }
            var target = index + step
            while mapLayout.orderedIDs.indices.contains(target) {
                let candidate = mapLayout.orderedIDs[target]
                if let column {
                    guard let next = mapLayout.nodes[candidate], next.rootID == column.rootID, next.depth > 0 else {
                        break
                    }
                    if next.side != column.side {
                        target += step
                        continue
                    }
                }
                select(candidate)
                break
            }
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
        if let peer = session.otherBoardForHistory(undoing: true) { workspace?.commitEdits(in: peer) }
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
        if let peer = session.otherBoardForHistory(undoing: false) { workspace?.commitEdits(in: peer) }
        session.redo()
        changed()
    }

    @objc func copy(_ sender: Any?) { copyBranches(to: .general) }
    @objc func cut(_ sender: Any?) { copyBranches(to: .general, forCut: true) }

    func copyBranches(to pasteboard: NSPasteboard, forCut: Bool = false) {
        guard !forCut || !session.isReadOnly else { return }
        workspace?.commitEdits(in: session.id)
        guard let forest = session.board.copiedBranches(selected),
            let data = try? JSONEncoder().encode(forest)
        else { return }
        let item = NSPasteboardItem()
        item.setData(data, forType: Self.branchPasteboardType)
        item.setString(forest.textOutline, forType: .string)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { return }
        if forCut {
            workspace?.beginBranchCut(on: session.id, forest: forest, pasteboard: pasteboard)
        } else {
            workspace?.cancelBranchCut()
        }
        displayBranchCut(workspace?.branchCut)
        actions?.hint = EditorActions.defaultHint
    }

    private var canDuplicateSelection: Bool {
        guard !session.isReadOnly, !selected.isEmpty else { return false }
        return selected.count != 1 || selected.first.flatMap { session.board.nodes[$0]?.content.kind } != .gitChanges
    }

    func duplicateSelection() {
        guard canDuplicateSelection else { return }
        finishEditing()
        workspace?.commitEdits(in: session.id)
        let board = session.board
        let roots = board.roots.filter { selected.contains($0.id) }
        var positions: [UUID: CGPoint] = [:]
        if !roots.isEmpty {
            let layout = placementLayout
            let area = roots.compactMap { layout.nodes[$0.id]?.subtreeBounds }.reduce(CGRect.null) { $0.union($1) }
            if !area.isNull {
                var offset = area.height + MapMetrics.rootGap
                let proposed = area.offsetBy(dx: 0, dy: offset)
                if layout.roots.contains(where: { layout.nodes[$0.id]?.subtreeBounds.intersects(proposed) == true }) {
                    offset = layout.bounds.maxY + MapMetrics.rootGap - area.minY
                }
                for root in roots { positions[root.id] = CGPoint(x: root.position.x, y: root.position.y + offset) }
            }
        }
        do {
            guard let copy = try board.duplicatingBranches(selected, rootPositions: positions) else { return }
            if session.apply(copy.edit, named: "Duplicate") {
                selected = Set(copy.ids)
                revealAfterLayout = copy.ids.first
            }
            changed()
        } catch { reportBranchError(error) }
    }

    @objc func paste(_ sender: Any?) { pasteBranches(from: .general) }

    private var acceptsPlainTextPaste: Bool { !session.isReadOnly && selected.count <= 1 }

    var plainTextPasteTarget: NSResponder? {
        guard !session.isReadOnly, let responder = window?.firstResponder else { return nil }
        if responder === self { return acceptsPlainTextPaste ? self : nil }
        return responder === editor ? responder : nil
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        guard plainTextPasteTarget === self else { return }
        pasteBranches(from: .general, asPlainText: true)
    }

    func pasteBranches(from pasteboard: NSPasteboard, asPlainText: Bool = false) {
        guard !session.isReadOnly else { return }
        finishEditing()
        guard selected.count <= 1 else {
            actions?.hint = Self.singleSelectionHint
            return
        }
        let besideNote = selectionContainsNote
        let parent = besideNote ? nil : selected.first
        do {
            if let cut = workspace?.branchCut, cut.pasteboard.name == pasteboard.name {
                if !cut.matches(pasteboard) {
                    workspace?.cancelBranchCut()
                    displayBranchCut(nil)
                } else if !asPlainText {
                    try pasteCut(cut, under: parent)
                    return
                }
            }
            guard
                let paste = try editForPasting(
                    from: pasteboard, under: parent, besideNote: besideNote, asPlainText: asPlainText)
            else {
                return
            }
            if session.apply(paste.edit, named: asPlainText ? "Paste as Plain Text" : "Paste Topics") {
                selected = Set(paste.ids)
                revealAfterLayout = paste.ids.first
            }
            changed()
        } catch { reportBranchError(error) }
    }

    private func pasteCut(_ cut: WorkspaceStore.BranchCut, under parent: UUID?) throws {
        guard let workspace, let source = workspace.board(cut.boardID) else { return }
        workspace.commitEdits(in: source.id)
        if source !== session { workspace.commitEdits(in: session.id) }
        let board = source.board
        let ids = board.topLevelSelection(cut.roots)
        guard ids.count == cut.roots.count else {
            workspace.cancelBranchCut()
            displayBranchCut(nil)
            actions?.hint = "The cut selection changed. Select the branches and cut again."
            return
        }
        let loose = parent == nil ? ids : ids.filter { board.nodes[$0]?.content.kind == .note }
        let positions: [UUID: CGPoint]
        if loose.isEmpty {
            positions = [:]
        } else if let forest = board.copiedBranches(Set(loose)) {
            positions = stackedRootPositions(
                loose, in: measuredLayout(forest),
                startingAt: loose.allSatisfy { board.nodes[$0]?.content.kind == .note } ? nextNotePosition() : nil)
        } else {
            return
        }
        if source === session {
            if let edit = try board.pastingMove(ids, under: parent, rootPositions: positions),
                !session.apply(edit, named: "Move Branches")
            {
                changed()
                return
            }
        } else {
            try workspace.transferBranches(cut.roots, from: source, to: session, under: parent, positions: positions)
        }
        workspace.cancelBranchCut()
        selected = Set(ids)
        revealAfterLayout = ids.first
        displayBranchCut(nil)
        changed()
    }

    private func reportBranchError(_ error: Error) {
        switch error {
        case BranchPasteError.missingCopiedWorktree:
            actions?.hint = "Copy the Worktree to include its Git Changes card."
        case BranchPasteError.incompatibleLocation:
            actions?.hint = "Choose a destination that supports these branches."
        case BranchPasteError.descendantDestination:
            actions?.hint = "Choose a destination outside the cut branches."
        case let problem as ResourcePlacementProblem:
            actions?.hint = problem.message
        case let issue as WorkspaceIssue:
            actions?.hint = issue.localizedDescription
        case BranchPasteError.topicLimit:
            actions?.hint = boardNodeLimitMessage
        default:
            actions?.hint = "The copied branches could not be read."
        }
    }

    private func editForPasting(from pasteboard: NSPasteboard, under parent: UUID?, besideNote: Bool, asPlainText: Bool)
        throws
        -> (edit: BoardEdit, ids: [UUID])?
    {
        if !asPlainText, let data = pasteboard.data(forType: Self.branchPasteboardType) {
            let forest = try JSONDecoder().decode(MindMapBoard.self, from: data).validated()
            let notes = forest.roots.filter { forest.nodes[$0.id]?.content.kind == .note }
            let loose = parent == nil ? forest.roots : notes
            let positions =
                loose.isEmpty
                ? [:]
                : stackedRootPositions(
                    loose.map(\.id), in: measuredLayout(forest), startingAt: loose == notes ? nextNotePosition() : nil)
            return try session.board.pastingBranches(forest, under: parent, rootPositions: positions)
        }
        let text: String?
        if asPlainText {
            text = pasteboard.plainTextForPasting
        } else {
            let markdown = pasteboard.string(forType: DocumentTextView.markdownType)
            let plain = pasteboard.string(forType: .string)
            if !besideNote, let source = markdown ?? plain,
                let outline = try session.board.pastingTextOutline(
                    source, under: parent,
                    positionRoots: { forest in
                        self.stackedRootPositions(forest.roots.map(\.id), in: self.measuredLayout(forest))
                    })
            {
                return outline
            }
            text = plain ?? markdown
        }
        guard let text, !text.isEmpty else { return nil }
        var topic = MapNode(text: text, content: besideNote ? .note : .text)
        if besideNote && !asPlainText { topic = topic.withDocument(BlockDocument(markdown: text)) }
        guard
            let result = session.board.inserting(
                topic, parent: parent,
                position: besideNote ? nextNotePosition() : (parent == nil ? nextRootPosition() : .zero))
        else { return nil }
        return (result.edit, [result.id])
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
        case .text, .note, .branch: path = nil
        }
        if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }

    @objc private func addChildAction(_ sender: Any?) { insertNode(asChild: true) }
    @objc private func addSiblingAction(_ sender: Any?) { insertNode(asChild: false) }
    @objc private func addRootAction(_ sender: Any?) { insertRoot(at: contextPoint) }
    @objc private func addNoteAction(_ sender: Any?) { insertRoot(at: contextPoint, asNote: true) }
    @objc private func editAction(_ sender: Any?) { editSelection() }

    @objc private func expandNoteAction(_ sender: Any?) {
        editSelection()
        if edit?.note?.expanded == false { toggleNoteSize() }
    }
    @objc private func groupAction(_ sender: Any?) { groupSelection() }
    @objc private func addBoundaryAction(_ sender: Any?) { addBoundary() }
    @objc private func connectTopicsAction(_ sender: Any?) { connectTopics() }
    @objc private func reverseRelationshipAction(_ sender: Any?) { reverseRelationship() }
    @objc private func deleteAction(_ sender: Any?) { deleteSelection() }
    @objc private func deleteTopicOnlyAction(_ sender: Any?) { deleteSelection(keepingChildren: true) }
    @objc private func duplicateAction(_ sender: Any?) { duplicateSelection() }
    @objc private func expandBranchAction(_ sender: Any?) { showLevels(nil, inSelection: true) }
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

    private struct MarkerShortcut {
        let marker: NodeMarker?
        let session: BoardSession
        let selection: Set<UUID>
    }

    @objc private func performMarkerShortcut(_ sender: NSMenuItem) {
        guard let shortcut = sender.representedObject as? MarkerShortcut, session === shortcut.session else { return }
        if let marker = shortcut.marker {
            changeMarker(marker, category: marker.category, selection: shortcut.selection, toggle: true)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session === shortcut.session, self.selected == shortcut.selection else { return }
                self.showMarkers()
            }
        }
    }

    private func addMarkerShortcuts(to menu: NSMenu) {
        let icons = selected.allSatisfy { session.board.nodes[$0]?.content.kind == .text }
        let palette = MarkerShortcutPalette(title: "")
        func add(_ marker: NodeMarker?, applied: NSControl.StateValue = .off) {
            let item = NSMenuItem(title: "", action: #selector(performMarkerShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MarkerShortcut(marker: marker, session: session, selection: selected)
            let label = marker?.label ?? "More Markers…"
            item.toolTip = label
            item.setAccessibilityLabel(label)
            if marker != nil { item.setAccessibilityValue(NSNumber(value: applied == .mixed ? 2 : applied.rawValue)) }
            item.view = MarkerShortcutView(marker: marker, applied: applied)
            palette.addItem(item)
        }
        for marker in session.markerUsage.suggestions(board: session.board, icons: icons) {
            let hits = selected.reduce(0) { $0 + (session.board.nodes[$1]?.markers.contains(marker) == true ? 1 : 0) }
            add(marker, applied: hits == 0 ? .off : (hits == selected.count ? .on : .mixed))
        }
        add(nil)
        let item = NSMenuItem()
        item.submenu = palette
        menu.addItem(item)
    }

    func showMarkers(_ category: MarkerCategory = .tag, anchorID: UUID? = nil, direct: Bool = false) {
        guard !session.isReadOnly, !selected.isEmpty, !selectionContainsNote else { return }
        finishEditing()
        guard let window,
            let anchorID = anchorID ?? mapLayout.hitTest(contextPoint).flatMap({ selected.contains($0) ? $0 : nil })
                ?? selected.first, selected.contains(anchorID), mapLayout.nodes[anchorID] != nil
        else { return }
        closeNodeForm()
        let selection = selected
        let current = session
        let panel = MarkerPanel { [weak self] in
            guard let self, self.session === current, let window = self.window, current.board.nodes[anchorID] != nil,
                let placement = self.mapLayout.nodes[anchorID]
            else { return nil }
            let rect = self.viewRect(placement.frame).intersection(self.visibleRect)
            guard !rect.isEmpty else { return nil }
            return window.convertToScreen(self.convert(rect, to: nil))
        } didClose: { [weak self] closed in
            if self?.markerPanel === closed { self?.markerPanel = nil }
        }
        let picker = MarkerPicker(
            session: current, selection: selection, category: category,
            permitsIcons: selection.allSatisfy { current.board.nodes[$0]?.content.kind == .text }
        ) { [weak self, weak panel] marker, type in
            guard let self, self.session === current else { return }
            self.changeMarker(marker, category: type, selection: selection, toggle: type != .priority)
            if direct && type == .priority { panel?.close() }
        }
        markerPanel = panel
        panel.present(picker, in: window)
    }

    private func changeMarker(_ marker: NodeMarker?, category: MarkerCategory, selection: Set<UUID>, toggle: Bool) {
        guard !session.isReadOnly, !selection.isEmpty,
            selection.allSatisfy({ session.board.nodes[$0]?.content.kind.supportsMarkers == true })
        else { return }
        let edit: BoardEdit?
        var uses: [NodeMarker] = []
        if let marker {
            let enabled = !toggle || !selection.allSatisfy { session.board.nodes[$0]?.markers.contains(marker) == true }
            edit = session.board.setting(marker, enabled: enabled, on: selection)
            if enabled { uses = [marker] }
        } else {
            let changes = selection.compactMap { id -> NodeReplacement? in
                guard var node = session.board.nodes[id] else { return nil }
                let old = node.markers
                if category == .priority {
                    node.markers.priority = nil
                } else if category == .icon {
                    node.markers.replaceIcons(with: [])
                }
                return old == node.markers ? nil : NodeReplacement(id: id, node: node)
            }
            edit = changes.isEmpty ? nil : BoardEdit(nodes: changes)
        }
        if session.apply(edit, named: "Change Markers", usedMarkers: uses) {
            changed(refreshingLayout: true)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        endConnecting()
        finishEditing()
        contextPoint = camera.worldPoint(localPoint(event))
        let node = mapLayout.hitTest(contextPoint).flatMap { session.board.nodes[$0] }
        let item = node == nil ? annotationHitTest(contextPoint) : nil
        if let node {
            if !selected.contains(node.id) { select(node.id) }
            window?.makeFirstResponder(self)
        } else if let item {
            selectAnnotation(item)
        } else {
            selectedAnnotation = nil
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
        func addClipboard(_ copyTitle: String) {
            if !session.isReadOnly { add("Cut", #selector(cut(_:)), symbol: "scissors") }
            add(copyTitle, #selector(copy(_:)), symbol: "doc.on.doc", key: "c", modifiers: .command)
            if selected.count == 1, !session.isReadOnly {
                add("Paste", #selector(paste(_:)), symbol: "document.on.clipboard")
            }
            if canDuplicateSelection {
                add("Duplicate", #selector(duplicateAction(_:)), symbol: "plus.square.on.square")
            }
        }

        if let item {
            add(item.editTitle + "…", #selector(editAction(_:)), symbol: "pencil")
            if case .relationship = item {
                add("Reverse Direction", #selector(reverseRelationshipAction(_:)), symbol: "arrow.left.arrow.right")
            }
            menu.addItem(.separator())
            add(
                item.target == .boundary ? "Delete Boundary" : "Delete Relationship", #selector(deleteAction(_:)),
                symbol: "trash")
            return menu
        }
        if node != nil {
            if !selectionContainsNote {
                if !session.isReadOnly {
                    addMarkerShortcuts(to: menu)
                    menu.addItem(.separator())
                }
                if selected.count <= 2, !session.isReadOnly {
                    add(
                        EditorActions.connectTitle(pair: selected.count == 2), #selector(connectTopicsAction(_:)),
                        symbol: "arrow.up.right")
                }
                if !session.isReadOnly, session.board.boundaryMembers(for: selected) != nil {
                    add("Add Boundary", #selector(addBoundaryAction(_:)), symbol: "rectangle.dashed")
                }
                add("Group Under New Topic", #selector(groupAction(_:)), symbol: "rectangle.3.group")
            }
            if selected.count > 1 {
                addClipboard(selectionContainsNote ? "Copy Selection" : "Copy Branches")
                add("Delete", #selector(deleteAction(_:)), symbol: "trash")
                return menu
            }
        }
        if node?.content.kind == .note {
            add("Edit Sticky Note", #selector(editAction(_:)), symbol: "pencil")
            add("Expand Sticky Note", #selector(expandNoteAction(_:)), symbol: "arrow.up.left.and.arrow.down.right")
            addClipboard("Copy Sticky Note")
            add("Delete", #selector(deleteAction(_:)), symbol: "trash")
            return menu
        }
        if node == nil {
            add(
                "Add Root", #selector(addRootAction(_:)), symbol: "plus.square", key: "r",
                modifiers: [.command, .shift])
            add("Add Sticky Note", #selector(addNoteAction(_:)), symbol: NodeKind.note.symbol)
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
            if !session.isReadOnly, let style = session.board.layoutStyle(ofRoot: node.id) {
                let submenu = NSMenu()
                for option in TreeLayoutStyle.allCases {
                    let item = submenu.addItem(
                        withTitle: option.menuTitle, action: #selector(treeLayoutAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = option.rawValue
                    item.state = option == style ? .on : .off
                }
                let parent = menu.addItem(withTitle: "Layout", action: nil, keyEquivalent: "")
                parent.image = CanvasStyle.contextMenuImage(named: "arrow.left.and.right")
                parent.submenu = submenu
            }
            add(
                branchFocus?.root == node.id ? "Exit Branch Focus" : "Focus on Branch",
                #selector(focusBranchAction(_:)), symbol: "scope")
            if !node.children.isEmpty, !session.isReadOnly {
                add(
                    "Expand Entire Branch", #selector(expandBranchAction(_:)),
                    symbol: "arrow.up.left.and.arrow.down.right")
            }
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
            addClipboard("Copy Branch")
            if !node.children.isEmpty, !session.isReadOnly {
                add("Delete Topic Only", #selector(deleteTopicOnlyAction(_:)), symbol: "minus.square")
            }
            add(
                "Delete", #selector(deleteAction(_:)), symbol: "trash",
                key: String(UnicodeScalar(NSBackspaceCharacter)!))
        } else {
            if !session.isReadOnly {
                add("Paste", #selector(paste(_:)), symbol: "document.on.clipboard")
            }
            add(
                "Fit Content", #selector(fitContentAction(_:)), symbol: "viewfinder", key: "0",
                modifiers: [.command, .shift])
        }
        return menu
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selected.isEmpty }
        if item.action == #selector(cut(_:)) { return !selected.isEmpty && !session.isReadOnly }
        if item.action == #selector(duplicateAction(_:)) { return canDuplicateSelection }
        if item.action == #selector(paste(_:)) {
            return !session.isReadOnly && selected.count <= 1
                && NSPasteboard.general.availableType(
                    from: [Self.branchPasteboardType, DocumentTextView.markdownType, .string]) != nil
        }
        if item.action == #selector(pasteAsPlainText(_:)) { return plainTextPasteTarget === self }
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
            case .note: roleDescription = "sticky note"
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
                [
                    paneStatus, agentEditStatus, detail,
                    !node.content.kind.supportsMarkers || node.markers.isEmpty
                        ? nil
                        : ([node.markers.priority.map { NodeMarker.priority($0).label }].compactMap { $0 }
                            + node.markers.icons.map { NodeMarker.icon($0).label } + node.markers.tags.map(\.name))
                            .joined(separator: ", "),
                    node.content.kind == .note ? nil : children,
                ].compactMap { $0 }
                    .joined(separator: ", "))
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
        var elements: [Any] = accessibilityOrder.flatMap { id -> [Any] in
            guard let topic = accessibilityNodes[id] else { return [] }
            if camera.scale >= CanvasStyle.textDetailScale, let disclosure = accessibilityDisclosures[id] {
                if let summary = accessibilityAgentSummaries[id] { return [topic, disclosure, summary] }
                return [topic, disclosure]
            }
            return [topic]
        }
        let visible = renderer?.relationships.visibleIDs(in: camera.worldRect(bounds)) ?? []
        let visibleIDs = Set(visible)
        accessibilityRelationships = accessibilityRelationships.filter { visibleIDs.contains($0.key) }
        for id in visible {
            guard let arrow = session.board.relationships[id], let source = session.board.nodes[arrow.source],
                let target = session.board.nodes[arrow.target]
            else { continue }
            let element = accessibilityRelationships[id] ?? RelationshipAccessibilityElement(id: id, canvas: self)
            accessibilityRelationships[id] = element
            element.setAccessibilityLabel("\(source.title) → \(target.title)")
            element.setAccessibilityValue(arrow.label)
            element.setAccessibilitySelected(selectedRelationshipID == id)
            elements.append(element)
        }
        let groups = renderer?.boundaries.visibleIDs(in: camera.worldRect(bounds)) ?? []
        let groupIDs = Set(groups)
        accessibilityBoundaries = accessibilityBoundaries.filter { groupIDs.contains($0.key) }
        for id in groups {
            guard let boundary = session.board.boundaries[id] else { continue }
            let element = accessibilityBoundaries[id] ?? BoundaryAccessibilityElement(id: id, canvas: self)
            accessibilityBoundaries[id] = element
            element.setAccessibilityLabel(boundary.title.isEmpty ? "Boundary" : boundary.title)
            let first = boundary.members.first.flatMap { session.board.nodes[$0]?.title } ?? ""
            let last = boundary.members.last.flatMap { session.board.nodes[$0]?.title } ?? ""
            element.setAccessibilityValue(boundary.members.count == 1 ? first : "\(first) through \(last)")
            element.setAccessibilitySelected(selectedBoundaryID == id)
            elements.append(element)
        }
        if let editor = annotationEditor { return elements + [editor.field] }
        if let field = worktreeNameField { return elements + [field] }
        if let note = edit?.note { return elements + [note.textView] + note.subviews.compactMap { $0 as? NSButton } }
        return editor.map { elements + [$0] } ?? elements
    }

    fileprivate func accessibilityFrame(for id: UUID) -> CGRect {
        guard let window, let frame = mapLayout.nodes[id]?.frame else { return .zero }
        return window.convertToScreen(convert(viewRect(frame), to: nil))
    }

    fileprivate func annotationAccessibilityFrame(_ item: CanvasAnnotation) -> CGRect {
        guard let window, let anchor = annotationAnchor(item) else { return .zero }
        let frame = viewRect(anchor).insetBy(dx: -CanvasStyle.relationshipHitRadius, dy: 0)
        return window.convertToScreen(convert(frame, to: nil))
    }

    fileprivate func accessibilityDisclosureFrame(for id: UUID) -> CGRect {
        guard let window, let placement = mapLayout.nodes[id] else { return .zero }
        let count = placement.children.isEmpty ? placement.descendantCount : 0
        return window.convertToScreen(
            convert(
                viewRect(CanvasStyle.disclosureFrame(for: placement.frame, hiddenCount: count, side: placement.side)),
                to: nil))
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

nonisolated class AnnotationAccessibilityElement: NSAccessibilityElement {
    private let item: CanvasAnnotation
    private weak var canvas: MindMapCanvasView?

    init(_ item: CanvasAnnotation, canvas: MindMapCanvasView) {
        self.item = item
        self.canvas = canvas
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityParent(canvas)
    }

    override func accessibilityFrame() -> NSRect {
        let owner = canvas
        let item = item
        return MainActor.assumeIsolated { owner?.annotationAccessibilityFrame(item) ?? .zero }
    }

    override func accessibilityPerformPress() -> Bool {
        let owner = canvas
        let item = item
        return MainActor.assumeIsolated {
            owner?.selectAnnotation(item)
            return owner != nil
        }
    }
}

nonisolated final class RelationshipAccessibilityElement: AnnotationAccessibilityElement {
    init(id: UUID, canvas: MindMapCanvasView) {
        super.init(.relationship(id), canvas: canvas)
        setAccessibilityRoleDescription("topic relationship")
        setAccessibilityHelp("Select the relationship. Press Return to edit its label.")
    }
}

nonisolated final class BoundaryAccessibilityElement: AnnotationAccessibilityElement {
    init(id: UUID, canvas: MindMapCanvasView) {
        super.init(.boundary(id), canvas: canvas)
        setAccessibilityRoleDescription("topic boundary")
        setAccessibilityHelp("Select the boundary. Press Return to edit its title.")
    }
}

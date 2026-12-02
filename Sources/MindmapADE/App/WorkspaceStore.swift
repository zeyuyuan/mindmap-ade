import AppKit
import BlockDocuments
import Darwin
import MindMapCore
import Observation

nonisolated let boardNodeLimitMessage =
    "A board can have up to \(MindMapBoard.maximumNodeCount.formatted()) topics."

enum AgentMapChange: String {
    case added = "Agent Added Topic"
    case edited = "Agent Edited Topic"
    case moved = "Agent Moved Topic"
    case removed = "Agent Removed Topic"
    case registeredWorktree = "Agent Registered Worktree"
    case registeredGitChanges = "Agent Registered Git Changes"

    var status: String {
        switch self {
        case .added: "Agent added a topic"
        case .edited: "Agent edited a topic"
        case .moved: "Agent moved a topic"
        case .removed: "Agent removed a topic"
        case .registeredWorktree: "Agent updated a worktree topic"
        case .registeredGitChanges: "Agent registered Git changes"
        }
    }
}

@Observable
final class BoardSession: Identifiable {
    struct AgentEditNotice {
        let change: AgentMapChange
        let undoTime: ContinuousClock.Instant
        let expiresAt: ContinuousClock.Instant
    }

    private final class Transfer {
        weak var source: BoardSession?
        weak var destination: BoardSession?
        var isAvailable = true

        init(from source: BoardSession, to destination: BoardSession) {
            self.source = source
            self.destination = destination
        }

        func otherBoard(than session: BoardSession) -> BoardSession? {
            source === session ? destination : source
        }
    }

    private struct HistoryEntry {
        let edit: BoardEdit
        let appliedNodes: [NodeReplacement]
        let action: String
        let uses: [MarkerUsage.Use]
        let agentTopics: Set<UUID>
        let transfer: Transfer?
        let time = ContinuousClock.now

        init(
            edit: BoardEdit, appliedTo board: MindMapBoard, action: String, agentTopics: Set<UUID> = [],
            uses: [MarkerUsage.Use] = [], transfer: Transfer? = nil
        ) {
            self.edit = edit
            appliedNodes = edit.nodes.map { NodeReplacement(id: $0.id, node: board.nodes[$0.id]) }
            self.action = action
            self.uses = uses
            self.agentTopics = agentTopics
            self.transfer = transfer
        }

        func replay(on board: MindMapBoard) -> BoardEdit {
            var replay = edit
            var syncedCardsToRemove: [NodeReplacement] = []
            // Draft updates can change fields outside the undo history.
            replay.nodes = zip(edit.nodes, appliedNodes).compactMap { replacement, original in
                guard let source = original.node else { return replacement }
                guard let current = board.nodes[replacement.id] else { return nil }
                guard let target = replacement.node else {
                    // Undoing a duplicated worktree also removes changes cards added later by Git sync.
                    if current.content.kind == .worktree, current.children != source.children {
                        let originalChildren = Set(source.children)
                        for child in current.children
                        where !originalChildren.contains(child) && board.nodes[child]?.content.kind == .gitChanges {
                            syncedCardsToRemove.append(NodeReplacement(id: child, node: nil))
                        }
                    }
                    return replacement
                }
                return NodeReplacement(
                    id: replacement.id, node: Self.applyingChanges(from: source, to: target, on: current, in: board))
            }
            replay.nodes.append(contentsOf: syncedCardsToRemove)
            return replay
        }

        /// Replay placement-specific differences onto the live branch, including edits that do not enter history.
        func carryLiveNodes(removing removal: BoardEdit, from board: MindMapBoard, into insertion: inout BoardEdit) {
            var departing: [UUID: MapNode] = [:]
            for change in removal.nodes where change.node == nil { departing[change.id] = board.nodes[change.id] }
            var recorded: [UUID: MapNode] = [:]
            for (change, original) in zip(edit.nodes, appliedNodes) where change.node == nil {
                recorded[change.id] = original.node
            }
            insertion.nodes = insertion.nodes.compactMap { change in
                guard let target = change.node, let original = recorded[change.id] else { return change }
                guard let live = departing.removeValue(forKey: change.id) else { return nil }
                var restored = Self.applyingChanges(from: original, to: target, on: live, in: board)
                // Only the reference to a prompt outside the branch changes when moving an Agent draft.
                if case .agent(var agent) = live.content, case .agent(let before) = original.content,
                    case .agent(let after) = target.content, agent.sourceTextID == before.sourceTextID
                {
                    agent.sourceTextID = after.sourceTextID
                    restored.content = .agent(agent)
                }
                return NodeReplacement(id: change.id, node: restored)
            }
            // Git sync may have added a changes card since the move.
            for (id, node) in departing where recorded[id] == nil {
                insertion.nodes.append(NodeReplacement(id: id, node: node))
            }
        }

        private static func applyingChanges(
            from source: MapNode, to target: MapNode, on live: MapNode, in board: MindMapBoard
        ) -> MapNode {
            var current = live
            if source.text != target.text || source.document != target.document {
                if let document = target.document {
                    current = current.withDocument(document)
                } else {
                    current.text = target.text
                }
            }
            if source.markers != target.markers { current.markers = target.markers }
            if source.content != target.content { current.content = target.content }
            if source.children != target.children {
                if current.content.kind == .worktree, current.children != source.children {
                    // Git sync inserts cards at the front and removes clean cards outside edit history.
                    let original = Set(source.children)
                    let restoring = Set(target.children)
                    let added = current.children.filter { !original.contains($0) && !restoring.contains($0) }
                    current.children =
                        added + target.children.filter { !original.contains($0) || board.nodes[$0] != nil }
                } else {
                    current.children = target.children
                }
            }
            if source.isCollapsed != target.isCollapsed { current.isCollapsed = target.isCollapsed }
            if source.branchLayout != target.branchLayout || source.children != target.children {
                if var layout = target.branchLayout {
                    // Out-of-history Git cards retain their placement during replay.
                    for id in current.children where layout.sides[id] == nil {
                        layout.sides[id] = current.branchLayout?.sides[id]
                    }
                    current.branchLayout = layout
                } else if source.branchLayout != nil {
                    current.branchLayout = nil
                }
            }
            return current
        }
    }

    struct WorktreeGitState: Equatable {
        let showsGitChanges: Bool
        let trackedExternalDirectories: [String]
    }

    let id: UUID
    private(set) var name: String
    private(set) var revision = 0
    private(set) var layoutRevision = 0
    private(set) var nodeCount: Int
    private(set) var gitProjectLocations: [UUID: ProjectLocation] = [:]
    private(set) var gitChangesNodeIDs: Set<UUID> = []
    private(set) var worktreeGitStates: [UUID: WorktreeGitState] = [:]
    private(set) var agentEditNotice: AgentEditNotice?
    private(set) var agentEditedTopics: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private(set) var board: MindMapBoard
    @ObservationIgnored private var measuredBranchHeights: [UUID: CGFloat] = [:]
    @ObservationIgnored var markerUsage = MarkerUsage.shared
    @ObservationIgnored private var undoStack: [HistoryEntry] = []
    @ObservationIgnored private var redoStack: [HistoryEntry] = []
    @ObservationIgnored private var agentEditExpiry: Task<Void, Never>?
    @ObservationIgnored var didChange: (() -> Void)?
    @ObservationIgnored var rejectTransfer: ((BoardEdit) -> String?)?
    @ObservationIgnored var rejectEdit: ((MindMapBoard, BoardEdit) -> String?)?
    @ObservationIgnored var isReadOnly = false
    private(set) var editError: String?
    var canUndo: Bool {
        _ = revision
        return undoStack.last.map { $0.transfer?.isAvailable != false } ?? false
    }
    var canRedo: Bool {
        _ = revision
        return redoStack.last.map { $0.transfer?.isAvailable != false } ?? false
    }

    var lastUndoTime: ContinuousClock.Instant? {
        _ = revision
        return canUndo ? undoStack.last?.time : nil
    }

    var undoTitle: String { undoStack.last.map { "Undo \($0.action)" } ?? "Undo" }
    var redoTitle: String { redoStack.last.map { "Redo \($0.action)" } ?? "Redo" }

    init(_ board: MindMapBoard) {
        self.board = board
        id = board.id
        name = board.name
        nodeCount = board.nodes.count
        for node in board.nodes.values {
            if let location = Self.gitProjectLocation(node) {
                gitProjectLocations[node.id] = location
            }
            if node.content.kind == .gitChanges {
                gitChangesNodeIDs.insert(node.id)
            }
            if let state = Self.worktreeGitState(node) {
                worktreeGitStates[node.id] = state
            }
        }
    }

    @discardableResult
    func apply(_ edit: BoardEdit?, named action: String, recordHistory: Bool = true, usedMarkers: [NodeMarker] = [])
        -> Bool
    {
        guard let edit, let inverse = applyChange(edit) else { return false }
        if recordHistory {
            record(HistoryEntry(edit: inverse, appliedTo: board, action: action, uses: markerUsage.record(usedMarkers)))
        }
        didChange?()
        return true
    }

    func applyAgentEdit(_ edit: BoardEdit, change: AgentMapChange, highlighting topics: Set<UUID>) -> Bool {
        guard let inverse = applyChange(edit) else { return false }
        let entry = HistoryEntry(edit: inverse, appliedTo: board, action: change.rawValue, agentTopics: topics)
        record(entry)
        let duration = CanvasStyle.agentEditHighlightDuration + .seconds(CanvasStyle.agentEditFadeDuration)
        let deadline = entry.time.advanced(by: duration)
        for id in topics { agentEditedTopics[id] = deadline }
        agentEditNotice = AgentEditNotice(change: change, undoTime: entry.time, expiresAt: deadline)
        scheduleAgentEditExpiry()
        didChange?()
        return true
    }

    func undo() { replayHistory(undoing: true) }
    func redo() { replayHistory(undoing: false) }

    func otherBoardForHistory(undoing: Bool) -> UUID? {
        (undoing ? undoStack : redoStack).last?.transfer?.otherBoard(than: self)?.id
    }

    /// Both documents advance together, including when Undo is invoked from the other window.
    static func transfer(
        _ removal: BoardEdit, from source: BoardSession, _ insertion: BoardEdit, to target: BoardSession
    )
        -> Bool
    {
        if let issue = source.rejectTransfer?(removal) {
            source.editError = issue
            return false
        }
        guard source !== target, source.accepts(removal), target.accepts(insertion) else { return false }
        let transfer = Transfer(from: source, to: target)
        for (session, edit) in [(source, removal), (target, insertion)] {
            let inverse = session.applyAccepted(edit)
            session.record(
                HistoryEntry(edit: inverse, appliedTo: session.board, action: "Move Branches", transfer: transfer))
        }
        source.didChange?()
        target.didChange?()
        return true
    }

    private func replayHistory(undoing: Bool) {
        guard let entry = (undoing ? undoStack : redoStack).last, entry.transfer?.isAvailable != false else { return }
        guard let link = entry.transfer else {
            let edit = entry.replay(on: board)
            guard accepts(edit) else { return }
            advanceHistory(entry, edit: edit, undoing: undoing)
            didChange?()
            return
        }
        guard let other = link.otherBoard(than: self) else { return }
        let history = undoing ? other.undoStack : other.redoStack
        guard let peer = history.last, peer.transfer === link else {
            editError = "First \(undoing ? "undo" : "redo") the newer changes in “\(other.name)”."
            return
        }
        let movingOut = (undoing ? link.destination : link.source) === self
        let (sender, removal, receiver, insertion) = movingOut ? (self, entry, other, peer) : (other, peer, self, entry)
        let outgoing = removal.replay(on: sender.board)
        var incoming = insertion.replay(on: receiver.board)
        removal.carryLiveNodes(removing: outgoing, from: sender.board, into: &incoming)
        if let issue = sender.rejectTransfer?(outgoing) {
            editError = issue
            return
        }
        for (session, edit) in [(sender, outgoing), (receiver, incoming)] {
            guard session.accepts(edit) else {
                editError = session.editError ?? "Restore “\(session.name)” before moving its branches."
                return
            }
        }
        sender.advanceHistory(removal, edit: outgoing, undoing: undoing)
        receiver.advanceHistory(insertion, edit: incoming, undoing: undoing)
        sender.didChange?()
        receiver.didChange?()
    }

    private func advanceHistory(_ entry: HistoryEntry, edit: BoardEdit, undoing: Bool) {
        let inverse = applyAccepted(edit)
        let reverse = HistoryEntry(
            edit: inverse, appliedTo: board, action: entry.action, uses: entry.uses, transfer: entry.transfer)
        if undoing {
            undoStack.removeLast()
            markerUsage.remove(entry.uses)
            redoStack.append(reverse)
            for id in entry.agentTopics { clearAgentHighlight(for: id) }
            if agentEditNotice?.undoTime == entry.time { agentEditNotice = nil }
        } else {
            redoStack.removeLast()
            markerUsage.add(entry.uses)
            undoStack.append(reverse)
        }
    }

    private func record(_ entry: HistoryEntry) {
        undoStack.append(entry)
        if undoStack.count > 100 { undoStack.removeFirst().transfer?.isAvailable = false }
        for old in redoStack { old.transfer?.isAvailable = false }
        redoStack.removeAll()
    }

    private func applyChange(_ edit: BoardEdit) -> BoardEdit? {
        guard accepts(edit) else { return nil }
        return applyAccepted(edit)
    }

    private func accepts(_ edit: BoardEdit) -> Bool {
        guard !isReadOnly else { return false }
        if board.nodes.count + edit.nodes.count > MindMapBoard.maximumNodeCount {
            var existsAfterEdit: [UUID: Bool] = [:]
            for replacement in edit.nodes { existsAfterEdit[replacement.id] = replacement.node != nil }
            let count = existsAfterEdit.reduce(board.nodes.count) { count, replacement in
                count + (replacement.value ? 1 : 0) - (board.nodes[replacement.key] != nil ? 1 : 0)
            }
            guard count <= MindMapBoard.maximumNodeCount else {
                editError = boardNodeLimitMessage
                return false
            }
        }
        editError = rejectEdit?(board, edit)
        return editError == nil
    }

    func rememberBranchHeights(in layout: MapLayout, including root: UUID? = nil) {
        guard root != nil || board.branchLayoutCount > 0 else {
            measuredBranchHeights.removeAll()
            return
        }
        var heights: [UUID: CGFloat] = [:]
        for placement in board.roots {
            guard let owner = board.nodes[placement.id], owner.id == root || owner.branchLayout != nil else { continue }
            for child in owner.children {
                heights[child] = layout.nodes[child]?.subtreeBounds.height ?? measuredBranchHeights[child]
            }
        }
        measuredBranchHeights = heights
    }

    private func changesGeometry(_ before: MapNode?, _ after: MapNode?) -> Bool {
        guard let before, let after else { return true }
        return before.children != after.children || before.isCollapsed != after.isCollapsed
            || before.branchLayout != after.branchLayout || before.content.kind != after.content.kind
            || (after.content.kind.supportsMarkers
                && (before.markers.tags != after.markers.tags
                    || before.markers.leadingCount != after.markers.leadingCount))
            || (after.content.kind != .note && before.title != after.title)
            || before.worktreeNameSuggestion != after.worktreeNameSuggestion
    }

    private func applyAccepted(_ edit: BoardEdit) -> BoardEdit {
        var needsLayout = edit.roots.map { $0 != board.roots } ?? false
        var visited = Set<UUID>()
        for replacement in edit.nodes {
            if needsLayout && measuredBranchHeights.isEmpty { break }
            guard changesGeometry(board.nodes[replacement.id], replacement.node) else { continue }
            needsLayout = true
            // Another edit can arrive before the canvas publishes the new measurements.
            if !measuredBranchHeights.isEmpty {
                var current: UUID? = replacement.id
                while let id = current, visited.insert(id).inserted {
                    if measuredBranchHeights.removeValue(forKey: id) != nil { break }
                    current = board.parents[id]
                }
            }
        }
        let inverse = board.apply(edit, branchHeights: measuredBranchHeights)
        for replacement in edit.nodes {
            let location = Self.gitProjectLocation(replacement.node)
            if gitProjectLocations[replacement.id] != location {
                gitProjectLocations[replacement.id] = location
            }
            if replacement.node?.content.kind == .gitChanges {
                gitChangesNodeIDs.insert(replacement.id)
            } else {
                gitChangesNodeIDs.remove(replacement.id)
            }
            let state = Self.worktreeGitState(replacement.node)
            if worktreeGitStates[replacement.id] != state {
                worktreeGitStates[replacement.id] = state
            }
            if replacement.node == nil { clearAgentHighlight(for: replacement.id) }
        }
        name = board.name
        nodeCount = board.nodes.count
        if needsLayout { layoutRevision += 1 }
        revision += 1
        return inverse
    }

    private func clearAgentHighlight(for id: UUID) {
        if agentEditedTopics[id] != nil { agentEditedTopics.removeValue(forKey: id) }
    }

    private func scheduleAgentEditExpiry() {
        agentEditExpiry?.cancel()
        let deadline = agentEditedTopics.values.min() ?? agentEditNotice?.expiresAt
        agentEditExpiry = deadline.map { deadline in
            Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let now = ContinuousClock.now
                let remaining = self.agentEditedTopics.filter { $0.value > now }
                if remaining.count != self.agentEditedTopics.count { self.agentEditedTopics = remaining }
                if let notice = self.agentEditNotice, notice.expiresAt <= now { self.agentEditNotice = nil }
                self.scheduleAgentEditExpiry()
            }
        }
    }

    private static func gitProjectLocation(_ node: MapNode?) -> ProjectLocation? {
        guard case .project(let project) = node?.content, let location = project.location,
            location.gitCommonDirectory != nil
        else { return nil }
        return location
    }

    private static func worktreeGitState(_ node: MapNode?) -> WorktreeGitState? {
        guard case .worktree(let worktree) = node?.content, worktree.location != nil else { return nil }
        return WorktreeGitState(
            showsGitChanges: worktree.showsGitChanges,
            trackedExternalDirectories: worktree.trackedExternalGitChanges.compactMap(\.directory))
    }
}

protocol WorkspacePersistence: Actor {
    nonisolated var directory: URL { get }
    func load() throws -> (WorkspaceArchive?, Bool)
    func save(_ archive: WorkspaceArchive) throws
}

actor WorkspaceDisk: WorkspacePersistence {
    nonisolated let directory: URL
    private var lockDescriptor: Int32 = -1
    private var hasWriteAccess = false

    init(directory: URL) { self.directory = directory }

    deinit {
        if lockDescriptor >= 0 { close(lockDescriptor) }
    }

    func load() throws -> (WorkspaceArchive?, Bool) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appendingPathComponent("workspace.lock").path
        lockDescriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        hasWriteAccess = lockDescriptor >= 0 && flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0
        let url = directory.appendingPathComponent("workspace.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return (nil, hasWriteAccess) }
        let data = try Data(contentsOf: url)
        return (try JSONDecoder().decode(WorkspaceArchive.self, from: data).validated(), hasWriteAccess)
    }

    func save(_ archive: WorkspaceArchive) throws {
        guard hasWriteAccess else { throw CocoaError(.fileWriteNoPermission) }
        guard archive.boards.allSatisfy({ $0.nodes.count <= MindMapBoard.maximumNodeCount }) else {
            throw WorkspaceIssue(boardNodeLimitMessage)
        }
        let data = try JSONEncoder().encode(archive)
        try data.write(to: directory.appendingPathComponent("workspace.json"), options: .atomic)
    }
}

@Observable
final class WorkspaceStore {
    enum SaveState: Equatable {
        case loading, saved, saving, failed
    }

    enum EditTarget {
        case topic, relationship, boundary

        func labelEdit(on board: MindMapBoard, id: UUID, text: String) -> BoardEdit? {
            switch self {
            case .relationship: board.labelingRelationship(id, with: text)
            case .boundary: board.titlingBoundary(id, with: text)
            case .topic: nil
            }
        }
    }

    private struct EditKey: Hashable {
        let boardID: UUID
        let nodeID: UUID
        var target: EditTarget = .topic
    }

    private struct EditingSession {
        let token: UUID
        var text: String?
        var draftMarkers: NodeMarkers?
        var documentSnapshot: (() -> BlockDocument)?
        var hasDraft: Bool { text != nil || documentSnapshot != nil || draftMarkers != nil }
        let commit: () -> Void
    }

    struct BoardDeletion: Identifiable {
        var id: UUID { session.id }
        let session: BoardSession
        let index: Int
        let time: ContinuousClock.Instant?
    }

    private(set) var boards: [BoardSession] = []
    private(set) var isLoading = true
    private(set) var isReadOnly = false
    private(set) var saveState = SaveState.loading
    var saveStatusText: String {
        if isReadOnly { return "Read Only" }
        switch saveState {
        case .loading: return "Loading…"
        case .saved: return "Saved locally"
        case .saving: return "Saving…"
        case .failed: return "Save Failed"
        }
    }
    private(set) var errorMessage: String?
    private(set) var deletedBoards: [BoardDeletion] = []
    struct BranchCut {
        let boardID: UUID
        let roots: Set<UUID>
        let topics: Set<UUID>
        let pasteboard: NSPasteboard
        let changeCount: Int

        func matches(_ clipboard: NSPasteboard) -> Bool {
            clipboard.name == pasteboard.name && clipboard.changeCount == changeCount
        }
    }

    private(set) var branchCut: BranchCut?
    @ObservationIgnored private var clipboardWatch: Task<Void, Never>?

    func beginBranchCut(on boardID: UUID, forest: MindMapBoard, pasteboard: NSPasteboard) {
        cancelBranchCut()
        let cut = BranchCut(
            boardID: boardID, roots: Set(forest.roots.map(\.id)), topics: Set(forest.nodes.keys),
            pasteboard: pasteboard, changeCount: pasteboard.changeCount)
        branchCut = cut
        // AppKit does not notify a pasteboard writer when another app replaces its contents.
        clipboardWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard self != nil else { return }
                if !cut.matches(pasteboard) {
                    self?.cancelBranchCut()
                    return
                }
            }
        }
    }

    func cancelBranchCut() {
        clipboardWatch?.cancel()
        clipboardWatch = nil
        branchCut = nil
    }
    var lastBoardDeletionTime: ContinuousClock.Instant? { deletedBoards.last?.time }
    @ObservationIgnored var cameras: [UUID: MapCamera] = [:]
    @ObservationIgnored private(set) var selections: [UUID: Set<UUID>] = [:]
    @ObservationIgnored var lastSelectedBoardID: UUID?
    @ObservationIgnored private var rightPane: RightPaneState?
    @ObservationIgnored private var rightPaneWindowID: UUID?
    var dataDirectory: URL { disk.directory }
    let git = GitWorkspace()
    let agentFiles: AgentRunFiles
    let interactiveShell: String
    var agentRuns: [NodeAddress: AgentRun] = [:]
    var recoveryIssues: [NodeAddress: AgentRecoveryIssue] = [:]
    var terminals: [NodeAddress: AgentTerminal] = [:]
    var gitChangesSummaries: [GitChangesTarget: GitChangesCardSummary] = [:]
    var connectedMapRuns: Set<UUID> = []
    var operations: Set<NodeAddress> = []
    @ObservationIgnored var isQuitting = false
    @ObservationIgnored var mcpListener: MCPListener?
    @ObservationIgnored var mcpGrants: [String: MCPGrant] = [:]
    let commandCodeConnection: CommandCodeConnection
    @ObservationIgnored var formClosers: [NodeAddress: (UUID, () -> Void)] = [:]
    @ObservationIgnored private let disk: any WorkspacePersistence
    @ObservationIgnored private var loadStarted = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    private var editingSessions: [EditKey: EditingSession] = [:]
    @ObservationIgnored private var saveRevision = 0

    init(disk: any WorkspacePersistence, interactiveShell: String = AgentCLI.interactiveShell) {
        self.disk = disk
        self.interactiveShell = interactiveShell
        agentFiles = AgentRunFiles(workspace: disk.directory)
        commandCodeConnection = CommandCodeConnection(directory: disk.directory)
    }

    convenience init(directory: URL? = nil) {
        let args = ProcessInfo.processInfo.arguments
        let destination: URL
        if let directory {
            destination = directory
        } else if let index = args.firstIndex(of: "--data-directory"), args.indices.contains(index + 1) {
            destination = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        } else {
            destination = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MindmapADE", isDirectory: true)
        }
        self.init(disk: WorkspaceDisk(directory: destination))
    }

    func loadIfNeeded() async {
        guard !loadStarted else { return }
        loadStarted = true
        do {
            let (archive, writable) = try await disk.load()
            let value = archive ?? WorkspaceArchive(boards: [MindMapBoard()])
            var restoredRuns: [NodeAddress: AgentRun] = [:]
            for var run in value.agentRuns ?? [] {
                if run.cli == .commandCode, run.checkout != nil, run.conversationID == nil {
                    run.conversationID = await agentFiles.commandCodeSession(for: run.id)
                }
                if run.state.isActive {
                    run.state = run.state == .stopping ? .stopped : .interrupted
                    run.finishedAt = .now
                }
                restoredRuns[run.address] = run
            }
            if writable {
                let kept = restoredRuns.values.flatMap { run in [run.id, run.previousSnapshotID].compactMap { $0 } }
                await agentFiles.removeUnreferencedFiles(keeping: Set(kept))
            }
            isReadOnly = !writable
            cameras = value.cameras
            selections = value.selections ?? [:]
            lastSelectedBoardID = value.selectedBoardID
            boards = value.boards.map(makeSession)
            deletedBoards = (value.deletedBoards ?? []).map {
                let session = makeSession($0.board)
                session.isReadOnly = true
                return BoardDeletion(session: session, index: $0.index, time: nil)
            }
            rightPane =
                value.rightPane
                ?? value.agentPane.map {
                    RightPaneState(address: $0.address, kind: .terminal, widthShare: $0.widthShare)
                }
            agentRuns = restoredRuns
            saveState = .saved
            if !writable { errorMessage = "This workspace is open in another app instance. Changes are disabled." }
        } catch {
            isReadOnly = true
            saveState = .failed
            errorMessage =
                "Could not open the saved workspace. The original file has been preserved. \(error.localizedDescription)"
        }
        isLoading = false
    }

    func board(_ id: UUID?) -> BoardSession? { boards.first { $0.id == id } }

    @discardableResult
    func createBoard() -> UUID? {
        guard !isReadOnly, !isLoading else { return nil }
        let session = makeSession(MindMapBoard(name: boards.isEmpty ? "Untitled" : "Untitled \(boards.count + 1)"))
        boards.append(session)
        scheduleSave()
        return session.id
    }

    func renameBoard(_ id: UUID, to name: String) {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let session = board(id), session.name != text else { return }
        session.apply(BoardEdit(name: text), named: "Rename Board")
    }

    func deleteBoard(_ id: UUID) {
        guard !isReadOnly, let index = boards.firstIndex(where: { $0.id == id }) else { return }
        guard !hasActiveWork(in: id) else { return }
        commitEdits(in: id)
        if branchCut?.boardID == id { cancelBranchCut() }
        let session = boards.remove(at: index)
        // Indices include the deleted boards so they can be restored in any order.
        var slot = index
        for occupied in deletedBoards.map(\.index).sorted() where occupied <= slot { slot += 1 }
        session.isReadOnly = true
        deletedBoards.append(BoardDeletion(session: session, index: slot, time: .now))
        scheduleSave()
    }

    func undoDeleteBoard() -> UUID? {
        guard let last = deletedBoards.last, last.time != nil else { return nil }
        return restoreBoard(last.id)
    }

    @discardableResult
    func restoreBoard(_ id: UUID) -> UUID? {
        guard !isReadOnly, let entry = deletedBoards.firstIndex(where: { $0.id == id }) else { return nil }
        let deletion = deletedBoards.remove(at: entry)
        let before = deletedBoards.filter { $0.index < deletion.index }.count
        deletion.session.isReadOnly = false
        boards.insert(deletion.session, at: min(max(0, deletion.index - before), boards.count))
        scheduleSave()
        return deletion.session.id
    }

    func moveBoards(from offsets: IndexSet, to destination: Int) {
        guard !isReadOnly else { return }
        let moving = offsets.sorted().map { boards[$0] }
        for index in offsets.sorted().reversed() { boards.remove(at: index) }
        let index = destination - offsets.filter { $0 < destination }.count
        boards.insert(contentsOf: moving, at: min(max(index, 0), boards.count))
        scheduleSave()
    }

    func rememberCamera(_ camera: MapCamera, for id: UUID) {
        guard cameras[id] != camera else { return }
        cameras[id] = camera
        scheduleSave()
    }

    func rememberSelection(_ selection: Set<UUID>, for id: UUID) {
        guard selections[id] != selection else { return }
        selections[id] = selection
        scheduleSave()
    }

    func canOpenGitChanges(at address: NodeAddress) -> Bool {
        board(address.boardID)?.board.nodes[address.nodeID]?.content.kind == .gitChanges
    }

    func canOpenRightPane(_ pane: RightPaneState) -> Bool {
        switch pane.kind {
        case .terminal: canOpenAgent(at: pane.address)
        case .gitChanges: canOpenGitChanges(at: pane.address)
        }
    }

    func restoreRightPane(for windowID: UUID) -> RightPaneState? {
        guard rightPaneWindowID == nil, let rightPane,
            rightPane.widthShare.isFinite, (0...1).contains(rightPane.widthShare),
            canOpenRightPane(rightPane)
        else { return nil }
        rightPaneWindowID = windowID
        return rightPane
    }

    func rememberRightPane(_ pane: RightPaneState?, from windowID: UUID) {
        guard pane != nil || rightPaneWindowID == windowID else { return }
        rightPaneWindowID = windowID
        guard rightPane != pane else { return }
        rightPane = pane
        scheduleSave()
    }

    func releaseRightPane(from windowID: UUID) {
        if rightPaneWindowID == windowID { rightPaneWindowID = nil }
    }

    func releaseAgentPane(from windowID: UUID) {
        releaseRightPane(from: windowID)
    }

    func recordGitChangesSnapshot(_ snapshot: GitChangesSnapshot, for target: GitChangesTarget) {
        let summary = GitChangesCardSummary(branchLabel: snapshot.branchLabel, cardDetail: snapshot.cardDetail)
        if gitChangesSummaries[target] != summary {
            gitChangesSummaries[target] = summary
        }
    }

    func defaultGitChangesBaseCommit(for worktreeID: UUID, in session: BoardSession) -> String? {
        guard case .worktree(let tree) = session.board.nodes[worktreeID]?.content else { return nil }
        if let creationCommit = tree.creationCommit, !creationCommit.isEmpty {
            return creationCommit
        }
        let matchingRuns = agentRuns.values.filter { run in
            guard run.address.boardID == session.id, let base = run.baseCommit, !base.isEmpty else { return false }
            return session.board.context(above: run.address.nodeID).worktreeID == worktreeID
        }
        let active = matchingRuns.filter { $0.state.isActive }
        if let earliestActive = active.min(by: { $0.startedAt < $1.startedAt }) {
            return earliestActive.baseCommit
        }
        return matchingRuns.max(by: { $0.startedAt < $1.startedAt })?.baseCommit
    }

    func gitChangesTarget(for nodeID: UUID, in board: MindMapBoard) -> GitChangesTarget? {
        guard case .gitChanges(let topic) = board.nodes[nodeID]?.content else { return nil }
        if let directory = topic.directory, !directory.isEmpty {
            let base = topic.baseCommit.flatMap { $0.isEmpty ? nil : $0 }
            return GitChangesTarget(directory: directory, baseCommit: base)
        }
        let scope = board.context(above: nodeID)
        guard scope.problem == nil, let worktree = scope.worktree else { return nil }
        let base =
            topic.baseCommit.flatMap { $0.isEmpty ? nil : $0 }
            ?? scope.worktreeID.flatMap { id -> String? in
                guard case .worktree(let tree) = board.nodes[id]?.content else { return nil }
                return tree.creationCommit
            }
        return GitChangesTarget(directory: worktree.directory, baseCommit: base)
    }

    func trackedGitChangesDirectories(under worktreeID: UUID, in board: MindMapBoard) -> Set<String> {
        guard let node = board.nodes[worktreeID], case .worktree(let tree) = node.content else { return [] }
        let ownDirectory = tree.location?.directory
        var directories = Set<String>()
        for childID in node.children {
            guard case .gitChanges(let topic) = board.nodes[childID]?.content else { continue }
            if let directory = topic.directory ?? ownDirectory, !directory.isEmpty {
                directories.insert(directory)
            }
        }
        return directories
    }

    func hasDefaultGitChanges(under worktreeID: UUID, in board: MindMapBoard) -> Bool {
        guard let node = board.nodes[worktreeID], case .worktree(let tree) = node.content else { return false }
        let ownDirectory = tree.location?.directory
        return node.children.contains { childID in
            guard case .gitChanges(let topic) = board.nodes[childID]?.content else { return false }
            return topic.directory == nil || (ownDirectory != nil && topic.directory == ownDirectory)
        }
    }

    func hasAnyGitChanges(under worktreeID: UUID, in board: MindMapBoard) -> Bool {
        guard let node = board.nodes[worktreeID], node.content.kind == .worktree else { return false }
        return node.children.contains { board.nodes[$0]?.content.kind == .gitChanges }
    }

    func hasGitChanges(for directory: String, under worktreeID: UUID, in board: MindMapBoard) -> Bool {
        guard let node = board.nodes[worktreeID], case .worktree(let tree) = node.content else { return false }
        let ownDirectory = tree.location?.directory
        return node.children.contains { childID in
            guard case .gitChanges(let topic) = board.nodes[childID]?.content else { return false }
            return (topic.directory ?? ownDirectory) == directory
        }
    }

    func gitChangesInsertIndex(under worktreeID: UUID, isOwnWorktree: Bool, in board: MindMapBoard) -> Int {
        if isOwnWorktree { return 0 }
        return board.nodes[worktreeID]?.children.prefix(while: { board.nodes[$0]?.content.kind == .gitChanges }).count
            ?? 0
    }

    /// Other configured Git projects and worktrees on this board not already tracked under the Worktree.
    func untrackedKnownGitDirectories(
        for worktreeID: UUID, in board: MindMapBoard
    ) -> [(label: String, directory: String)] {
        var seen = trackedGitChangesDirectories(under: worktreeID, in: board)
        if case .worktree(let tree) = board.nodes[worktreeID]?.content, let own = tree.location?.directory {
            seen.insert(own)
        }
        var result: [(label: String, directory: String)] = []
        for node in board.nodes.values {
            let entry: (String, String)?
            switch node.content {
            case .project(let project):
                if let location = project.location, location.gitCommonDirectory != nil {
                    entry = (node.title, location.directory)
                } else {
                    entry = nil
                }
            case .worktree(let worktree):
                if let location = worktree.location {
                    entry = ("\(location.name) (\(location.revisionLabel))", location.directory)
                } else {
                    entry = nil
                }
            case .text, .note, .branch, .agent, .gitChanges:
                entry = nil
            }
            if let (label, directory) = entry, seen.insert(directory).inserted {
                result.append((label: label, directory: directory))
            }
        }
        return result.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func select(_ id: UUID?) {
        guard lastSelectedBoardID != id else { return }
        lastSelectedBoardID = id
        scheduleSave()
    }

    /// A node has one editing owner. Taking over commits the previous owner's native editor first.
    func beginEditing(nodeID: UUID, boardID: UUID, target: EditTarget = .topic, commit: @escaping () -> Void) -> UUID {
        let key = EditKey(boardID: boardID, nodeID: nodeID, target: target)
        editingSessions[key]?.commit()
        let token = UUID()
        editingSessions[key] = EditingSession(token: token, commit: commit)
        return token
    }

    func rememberDraft(_ text: String, nodeID: UUID, boardID: UUID, token: UUID, target: EditTarget = .topic) {
        let key = EditKey(boardID: boardID, nodeID: nodeID, target: target)
        guard !isReadOnly, var edit = editingSessions[key], edit.token == token, edit.text != text else { return }
        edit.text = text
        editingSessions[key] = edit
        scheduleSave()
    }

    /// Materialize rich text only when the debounced save or an explicit flush needs it.
    func rememberDocumentDraft(nodeID: UUID, boardID: UUID, token: UUID, snapshot: @escaping () -> BlockDocument) {
        let key = EditKey(boardID: boardID, nodeID: nodeID)
        guard !isReadOnly, var edit = editingSessions[key], edit.token == token else { return }
        edit.documentSnapshot = snapshot
        editingSessions[key] = edit
        scheduleSave()
    }

    func rememberMarkers(_ markers: NodeMarkers, nodeID: UUID, boardID: UUID, token: UUID) {
        let key = EditKey(boardID: boardID, nodeID: nodeID)
        guard !isReadOnly, var edit = editingSessions[key], edit.token == token else { return }
        edit.draftMarkers = markers
        editingSessions[key] = edit
        scheduleSave()
    }

    func endEditing(nodeID: UUID, boardID: UUID, token: UUID, target: EditTarget = .topic) {
        let key = EditKey(boardID: boardID, nodeID: nodeID, target: target)
        guard let edit = editingSessions[key], edit.token == token else { return }
        editingSessions.removeValue(forKey: key)
        if edit.hasDraft { scheduleSave() }
    }

    func isEditing(_ address: NodeAddress) -> Bool {
        formClosers[address] != nil || editingSessions[EditKey(boardID: address.boardID, nodeID: address.nodeID)] != nil
    }

    func hasUnsavedTopicEdit(in boardID: UUID) -> Bool {
        editingSessions.contains { $0.key.boardID == boardID && $0.value.hasDraft }
    }

    func commitEdits(in boardID: UUID? = nil) {
        let commits = editingSessions.filter { boardID == nil || $0.key.boardID == boardID }.map { $0.value.commit }
        for commit in commits { commit() }
    }

    func revealData() { NSWorkspace.shared.open(disk.directory) }

    func flush() async throws {
        saveTask?.cancel()
        guard !isReadOnly, !isLoading else { return }
        saveRevision += 1
        saveState = .saving
        try await writeArchive(revision: saveRevision)
    }

    private func makeSession(_ board: MindMapBoard) -> BoardSession {
        let session = BoardSession(board)
        session.isReadOnly = isReadOnly
        session.didChange = { [weak self] in self?.scheduleSave() }
        session.rejectTransfer = { [weak self, id = board.id] edit in self?.transferProblem(removing: edit, from: id) }
        session.rejectEdit = { [weak self] board, edit in self?.rejection(of: edit, on: board) }
        return session
    }

    private func archive() -> WorkspaceArchive {
        let snapshots = boards.map { session in
            let pending = editingSessions.filter { $0.key.boardID == session.id && $0.value.hasDraft }
            guard !pending.isEmpty else { return session.board }
            var board = session.board
            let replacements = pending.compactMap { key, edit -> NodeReplacement? in
                if key.target != .topic {
                    if let text = edit.text, let change = key.target.labelEdit(on: board, id: key.nodeID, text: text) {
                        board.apply(change)
                    }
                    return nil
                }
                guard var node = board.nodes[key.nodeID] else { return nil }
                if let markers = edit.draftMarkers { node.markers = markers }
                if let snapshot = edit.documentSnapshot {
                    return NodeReplacement(id: key.nodeID, node: node.withDocument(snapshot()))
                }
                if let text = edit.text { node = node.applyingInlineText(text) }
                return NodeReplacement(id: key.nodeID, node: node)
            }
            board.apply(BoardEdit(nodes: replacements))
            return board
        }
        let retained = Dictionary(uniqueKeysWithValues: (boards + deletedBoards.map(\.session)).map { ($0.id, $0) })
        let runs = agentRuns.values.filter { run in
            retained[run.address.boardID]?.board.nodes[run.address.nodeID]?.content.kind == .agent
        }
        let savedPane = rightPane.flatMap { canOpenRightPane($0) ? $0 : nil }
        let legacyAgentPane = savedPane.flatMap {
            $0.kind == .terminal ? AgentPaneState(address: $0.address, widthShare: $0.widthShare) : nil
        }
        return WorkspaceArchive(
            boards: snapshots, cameras: cameras, selectedBoardID: lastSelectedBoardID, agentRuns: Array(runs),
            selections: selections.filter { retained[$0.key] != nil },
            agentPane: legacyAgentPane, rightPane: savedPane,
            deletedBoards: deletedBoards.map { DeletedBoardRecord(board: $0.session.board, index: $0.index) })
    }

    func scheduleSave() {
        guard !isReadOnly, !isLoading else { return }
        saveState = .saving
        saveRevision += 1
        let revision = saveRevision
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !Task.isCancelled, self.saveRevision == revision else { return }
            try? await self.writeArchive(revision: revision)
        }
    }

    private func writeArchive(revision: Int) async throws {
        do {
            try await disk.save(archive())
            if revision == saveRevision {
                errorMessage = nil
                saveState = .saved
            }
        } catch {
            if revision == saveRevision {
                errorMessage = "Changes could not be saved: \(error.localizedDescription)"
                saveState = .failed
            }
            throw error
        }
    }
}

extension MapNode {
    nonisolated var worktreeCreationDraft: WorktreeTopic? {
        guard case .worktree(let draft) = content, draft.location == nil, draft.choice.mode != .existing else {
            return nil
        }
        return draft
    }

    nonisolated var worktreeNameSuggestion: String? {
        guard let draft = worktreeCreationDraft else { return nil }
        return draft.choice.pendingPlan?.branch
            ?? GitWorkspace.names(for: WorktreeChoice(), id: id, title: GitWorkspace.nameSeed(for: self)).branch
    }

    func applyingInlineText(_ text: String) -> MapNode {
        var node = self
        if !content.kind.isResource {
            node.text = text
        } else if var draft = worktreeCreationDraft, draft.choice.branch != text {
            draft.choice.branch = text
            if draft.choice.pendingPlan?.branch != text.trimmingCharacters(in: .whitespacesAndNewlines) {
                draft.choice.pendingPlan = nil
            }
            node.content = .worktree(draft)
        }
        return node
    }
}

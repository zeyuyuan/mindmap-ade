import AppKit
import BlockDocuments
import Carbon.HIToolbox
import Darwin
import Foundation
import Testing

@testable import MindMapCore
@testable import MindmapADE

struct ScratchRepository {
    let home: URL
    let repository: URL
    let data: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("MindmapADE-\(UUID())")
        repository = home.appendingPathComponent("Project 中文")
        data = home.appendingPathComponent("Workspace")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"])
        try git([
            "-c", "user.name=Mindmap Tests", "-c", "user.email=qa@example.invalid",
            "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Seed scratch repository",
        ])
    }

    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        let result = try LocalCommand.run(
            executable: "/usr/bin/git", arguments: arguments, directory: repository.path,
            environment: ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") },
            timeout: .seconds(10))
        guard result.status == 0 else { throw WorkspaceIssue(result.diagnostic) }
        return result.output
    }

    fileprivate func commandCodeStub(_ body: String) throws -> URL {
        try cliStub(
            "test-command-code",
            #"""
            #!/bin/sh
            if [ "$2" = mcp ]; then
                printf '%s\n' "$3" >> mcp-commands
                exit 0
            fi
            \#(body)
            """#)
    }

    fileprivate func cliStub(_ name: String, _ script: String) throws -> URL {
        let executable = home.appendingPathComponent(name)
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    func cleanUp() { try? FileManager.default.removeItem(at: home) }
}

private actor LaunchTestDisk: WorkspacePersistence {
    nonisolated let directory: URL
    private var value: WorkspaceArchive
    private var rejectStart = false

    init(directory: URL, board: MindMapBoard) {
        self.directory = directory
        value = WorkspaceArchive(boards: [board])
    }

    init(directory: URL, boards: [MindMapBoard]) {
        self.directory = directory
        value = WorkspaceArchive(boards: boards)
    }

    func load() -> (WorkspaceArchive?, Bool) { (value, true) }

    func save(_ archive: WorkspaceArchive) throws {
        if rejectStart, archive.agentRuns?.contains(where: { $0.state == .starting }) == true {
            throw CocoaError(.fileWriteNoPermission)
        }
        value = archive
    }

    func rejectLaunchSave(_ reject: Bool) { rejectStart = reject }
    func snapshot() -> WorkspaceArchive { value }
}

@Suite(.serialized)
@MainActor
struct AgentWorkspaceTests {
    @Test func gitDiscoversUnicodeLinkedAndDetachedWorktreesAndResumesAnExactPlan() async throws {
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let git = GitWorkspace()
        let project = try await git.project(at: fixture.repository.path)
        let detached = fixture.home.appendingPathComponent("Detached notes")
        try fixture.git(["worktree", "add", "--detach", detached.path, "HEAD"])
        let linkedProject = try await git.project(at: detached.path)
        #expect(linkedProject.gitCommonDirectory == project.gitCommonDirectory)
        let existing = try await git.worktrees(for: linkedProject)
        #expect(existing.count == 2)
        #expect(existing.first?.isPrimary == true)
        #expect(existing.last?.branch == nil)

        var choice = WorktreeChoice(mode: .named)
        choice.name = "检查-01"
        choice.branch = "mindmap/verify"
        let id = UUID()
        let plan = try await git.plan(choice, id: id, title: "Verify", project: project, dataDirectory: fixture.data)
        let created = try await git.create(plan, in: project, resuming: false)
        #expect(created.directory.hasSuffix("/检查-01"))
        #expect(created.commit == plan.commit)
        #expect(created.branch == "mindmap/verify")
        await #expect(throws: WorkspaceIssue.self) { try await git.create(plan, in: project, resuming: false) }
        let retried = try await git.create(plan, in: project, resuming: true)
        #expect(retried == created)
        #expect(try await git.worktrees(for: project).count == 3)
        choice.name = "../outside"
        await #expect(throws: WorkspaceIssue.self) {
            try await git.plan(choice, id: id, title: "Verify", project: project, dataDirectory: fixture.data)
        }
    }

    @Test func automaticWorktreeCanUseACustomBranchAndAnEmptyBaseUsesCurrentHead() async throws {
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let git = GitWorkspace()
        let project = try await git.project(at: fixture.repository.path)
        let head = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        let node = MapNode(content: .draft(.worktree))
        var choice = WorktreeChoice()
        choice.base = ""
        choice.branch = "qa/editor-fix"

        let plan = try await git.plan(
            choice, id: node.id, title: GitWorkspace.nameSeed(for: node), project: project, dataDirectory: fixture.data)
        let location = try await git.create(plan, in: project, resuming: false)
        #expect(location.commit == head)
        #expect(location.branch == "qa/editor-fix")
        #expect(location.name.hasPrefix("worktree-"))
    }

    @Test func failedLaunchSaveRetainsOneWorktreeAndRetryStartsInThatExactDirectory() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        var project = ProjectTopic()
        project.location = try await GitWorkspace().project(at: fixture.repository.path)
        let root = MapNode(content: .project(project))
        var initial = MindMapBoard(root: root)
        let topic = AgentTopic(task: "Keep the task literal: `quote` $HOME")
        let executable = try fixture.commandCodeStub(
            #"""
            test -t 0 && pwd -P > actual-directory
            printf '%s' "$3" > actual-task
            set -m
            /bin/sh -c 'trap "" TERM HUP; echo $$ > child-pid.tmp; mv child-pid.tmp child-pid; exec /bin/sleep 99' &
            wait
            """#)
        let agent = MapNode(content: .agent(topic))
        initial.apply(try #require(initial.inserting(agent, parent: root.id)).edit)
        let disk = LaunchTestDisk(directory: fixture.data, board: initial)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let address = NodeAddress(boardID: session.id, nodeID: agent.id)
        await disk.rejectLaunchSave(true)
        await #expect(throws: CocoaError.self) {
            try await workspace.launchAgent(topic, at: address, detectCLI: { _ in .init(path: executable.path) })
        }
        #expect(workspace.terminals[address] == nil)
        let binding = try #require(session.board.context(above: agent.id).worktree)
        #expect(session.board.context(above: agent.id).projectID == root.id)
        #expect(workspace.agentRuns[address]?.state == .failed)
        #expect(try await workspace.git.worktrees(for: try #require(project.location)).count == 2)

        await disk.rejectLaunchSave(false)
        try await workspace.launchAgent(topic, at: address, detectCLI: { _ in .init(path: executable.path) })
        defer { workspace.stopAgent(at: address) }
        #expect(workspace.agentRuns[address]?.state == .running)
        #expect(session.board.context(above: agent.id).worktree == binding)
        let path = URL(fileURLWithPath: binding.directory)
        let marker = path.appendingPathComponent("actual-directory")
        let childMarker = path.appendingPathComponent("child-pid")
        try await waitUntil { FileManager.default.fileExists(atPath: childMarker.path) }
        let actual = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == binding.directory)
        let task = try String(contentsOf: path.appendingPathComponent("actual-task"), encoding: .utf8)
        #expect(task.hasSuffix(topic.task))
        let childPID = try #require(
            Int32(String(contentsOf: childMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let childSession = getsid(childPID)
        #expect(getpgid(childPID) != childSession)
        defer {
            if childSession > 0, getsid(childPID) == childSession { _ = kill(childPID, SIGKILL) }
        }
        await #expect(throws: WorkspaceIssue.self) {
            try await workspace.launchAgent(topic, at: address, detectCLI: { _ in .init(path: executable.path) })
        }
        let before = session.board
        let remove = try #require(before.deleting([agent.id]))
        #expect(!session.apply(remove, named: "Delete Active Agent"))
        #expect(session.board == before)
        session.undo()
        #expect(session.board == before)
        #expect(session.canUndo)
        workspace.stopAgent(at: address)
        try await waitUntil { workspace.agentRuns[address]?.state == .stopped && kill(childPID, 0) != 0 }
        try await workspace.flush()
        #expect(await disk.snapshot().agentRuns?.first?.state == .stopped)
        #expect(FileManager.default.fileExists(atPath: binding.directory))
    }

    @Test func projectShowsItsBoundCheckoutAndWorktreesDeriveFromLiveParentHead() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let linked = fixture.home.appendingPathComponent("Editor checkout")
        try fixture.git(["worktree", "add", "-b", "feature/editor", linked.path, "HEAD"])
        let author = [
            "-c", "user.name=Mindmap Tests", "-c", "user.email=qa@example.invalid", "-c", "commit.gpgsign=false",
        ]
        let root = MapNode(content: .draft(.project))
        let disk = LaunchTestDisk(directory: fixture.data, board: MindMapBoard(root: root))
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        func address(_ node: UUID) -> NodeAddress { NodeAddress(boardID: session.id, nodeID: node) }
        func insert(_ content: NodeContent, under parent: UUID) throws -> UUID {
            let result = try #require(session.board.inserting(MapNode(content: content), parent: parent))
            #expect(session.apply(result.edit, named: "Insert test topic"))
            return result.id
        }

        var project = ProjectTopic()
        project.directory = linked.path
        try await workspace.saveProject(project, at: address(root.id))
        let scope = session.board.context(startingAt: root.id)
        let binding = try #require(scope.project)
        #expect(session.board.nodes[root.id]?.children.isEmpty == true)
        #expect(session.gitProjectLocations == [root.id: binding])
        #expect(scope.worktree == nil)
        #expect(binding.directory == linked.resolvingSymlinksInPath().path)
        #expect(try await workspace.git.worktrees(for: binding).count == 2)
        #expect(try await workspace.git.checkoutLabel(for: binding) == "feature/editor")
        try await workspace.saveProject(project, at: address(root.id))
        #expect(session.board.nodes[root.id]?.children.isEmpty == true)

        var conversation = AgentTopic(task: "Use the project's selected checkout")
        let executable = try fixture.commandCodeStub("pwd -P > agent-directory")
        conversation.worktreeChoice = WorktreeChoice(mode: .existing)
        conversation.worktreeChoice.existingDirectory = binding.directory
        let directAgent = try insert(.agent(conversation), under: root.id)
        try await workspace.launchAgent(
            conversation, at: address(directAgent),
            detectCLI: { _ in
                .init(path: executable.path)
            })
        defer { workspace.stopAgent(at: address(directAgent)) }
        let marker = linked.appendingPathComponent("agent-directory")
        try await waitUntil {
            workspace.agentRuns[address(directAgent)]?.state.isActive == false
                && FileManager.default.fileExists(atPath: marker.path)
        }
        let actual = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == binding.directory)
        let explicitCheckout = try #require(session.board.parents[directAgent])
        #expect(session.board.parents[explicitCheckout] == root.id)
        #expect(session.board.context(above: directAgent).worktree?.directory == binding.directory)
        #expect(try await workspace.git.worktrees(for: binding).count == 2)

        try fixture.git(["-C", linked.path, "switch", "-c", "feature/editor-next"])
        try fixture.git(["-C", linked.path] + author + ["commit", "--allow-empty", "-m", "Editor commit"])
        #expect(try await workspace.git.checkoutLabel(for: binding) == "feature/editor-next")
        let worktree = try insert(.draft(.worktree), under: root.id)
        var parent = WorktreeTopic()
        parent.choice.mode = .named
        parent.choice.name = "legacy-folder"
        parent.choice.base = "main"
        parent.choice.branch = "feature/undo"
        try await workspace.saveWorktree(parent, at: address(worktree))
        let checkout = try #require(session.board.context(startingAt: worktree).worktree)
        let editorCommit = try fixture.git(["-C", linked.path, "rev-parse", "HEAD"])
            .trimmingCharacters(in: .newlines)
        #expect(checkout.commit == editorCommit)
        #expect(checkout.branch == "feature/undo")
        #expect(checkout.name.hasPrefix("worktree-"))

        try fixture.git(["-C", checkout.directory] + author + ["commit", "--allow-empty", "-m", "Undo commit"])
        let liveParentCommit = try fixture.git(["-C", checkout.directory, "rev-parse", "HEAD"])
            .trimmingCharacters(in: .newlines)
        var derived = WorktreeTopic()
        derived.choice.branch = "fix/undo"
        derived.choice.pendingPlan = WorktreePlan(
            directory: fixture.home.appendingPathComponent("Never created").path,
            gitCommonDirectory: checkout.gitCommonDirectory, branch: "fix/undo", commit: checkout.commit)
        let child = try insert(.worktree(derived), under: worktree)
        try await workspace.saveWorktree(derived, at: address(child))
        let childCheckout = try #require(session.board.context(startingAt: child).worktree)
        #expect(childCheckout.commit == liveParentCommit)
        #expect(childCheckout.commit != checkout.commit)
        #expect(session.board.nodes[child]?.title == "fix/undo")
        #expect(session.board.parents[child] == worktree)
        #expect(session.board.moving(child, to: root.id) == nil)

        let agent = try insert(.draft(.agent), under: child)
        #expect(session.board.context(above: agent).worktreeID == child)
        #expect(session.board.context(above: agent).worktree?.directory == childCheckout.directory)
        #expect(session.board.moving(agent, to: worktree) == nil)
        #expect(session.board.nodes[root.id]?.children == [explicitCheckout, worktree])
        #expect(session.board.parents[worktree] == root.id)
        #expect(try await workspace.git.worktrees(for: binding).count == 4)
    }

    @Test func legacyCustomDraftUsesDetectedCommandCodeAndBoardMapTools() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let executable = try fixture.commandCodeStub("exec /bin/sleep 30")
        let original = AgentTopic(task: "Test the map connection")
        let encoded = try JSONEncoder().encode(original)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let legacyLauncher: [String: Any] = [
            "kind": "custom", "executable": "/bin/false", "arguments": "legacy argument", "mapAccess": false,
        ]
        legacy["launcher"] = legacyLauncher
        legacy["name"] = "Saved conversation"
        let topic = try JSONDecoder().decode(AgentTopic.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(topic.task == original.task)
        #expect(topic.name == "Saved conversation")
        #expect(topic.cli == .commandCode)
        let git = GitWorkspace()
        var project = ProjectTopic()
        project.location = try await git.project(at: fixture.repository.path)
        let location = try await git.existing(fixture.repository.path, in: try #require(project.location))
        let root = MapNode(content: .project(project))
        let tree = MapNode(content: .worktree(WorktreeTopic(location: location)))
        let agent = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(agent, parent: tree.id)).edit)
        let release = MapNode(text: "Release plan")
        let longText = String(repeating: "准备 中文 👩🏽‍💻\n", count: 650) + "Café Gate"
        let requirement = MapNode(text: longText)
        board.apply(try #require(board.inserting(release, parent: root.id)).edit)
        board.apply(try #require(board.inserting(requirement, parent: release.id)).edit)
        board.apply(try #require(board.togglingCollapse(release.id)))
        let another = MindMapBoard(root: MapNode(text: "Café Gate on another board"))
        let disk = LaunchTestDisk(directory: fixture.data, boards: [board, another])
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let address = NodeAddress(boardID: board.id, nodeID: agent.id)
        await #expect(throws: WorkspaceIssue.self) {
            try await workspace.launchAgent(topic, at: address, detectCLI: { _ in nil })
        }
        try await workspace.launchAgent(topic, at: address, detectCLI: { _ in .init(path: executable.path) })
        defer { workspace.stopAgent(at: address) }
        #expect(workspace.agentRuns[address]?.state == .running)
        #expect(workspace.agentRuns[address]?.launcher.executable == executable.path)
        let token = try #require(workspace.mcpGrants.keys.first)
        let connection = try #require(workspace.mcpListener).path
        let commands = fixture.repository.appendingPathComponent("mcp-commands")
        #expect(try String(contentsOf: commands, encoding: .utf8).split(whereSeparator: \.isNewline) == ["add"])

        let initial = try await request(connection, token: token, method: "initialize")
        #expect(initial["result"] != nil)
        let denied = try await request(connection, token: "wrong-token", method: "tools/list")
        #expect(denied["error"] != nil)
        let catalog = try await request(connection, token: token, method: "tools/list")
        let tools = try #require((catalog["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        for tool in tools {
            let name = try #require(tool["name"] as? String)
            let annotations = try #require(tool["annotations"] as? [String: Bool])
            #expect(
                annotations["readOnlyHint"]
                    == ["get_context", "get_node", "get_selection", "search_nodes", "list_nodes"].contains(name))
            if name == "delete_node" { #expect(annotations["destructiveHint"] == true) }
        }
        let create: [String: Any] = ["name": "create_node", "arguments": ["text": "Child", "operationId": "add-1"]]
        let first = try await request(connection, token: token, method: "tools/call", params: create)
        let childID = try #require((toolResult(first)["nodeId"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(Set(session.agentEditedTopics.keys) == [childID])
        let firstDeadline = try #require(session.agentEditedTopics[childID])
        let repeated = try await request(connection, token: token, method: "tools/call", params: create)
        #expect(try toolResult(first)["nodeId"] as? String == toolResult(repeated)["nodeId"] as? String)
        #expect(session.agentEditedTopics[childID] == firstDeadline)
        #expect(session.board.nodes[agent.id]?.children == [childID])
        func call(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
            try await request(
                connection, token: token, method: "tools/call", params: ["name": name, "arguments": arguments])
        }
        let search = try toolResult(await call("search_nodes", ["query": "cafe gate"]))
        let matches = try #require(search["nodes"] as? [[String: Any]])
        #expect(matches.count == 1)
        let match = try #require(matches.first)
        #expect(match["id"] as? String == requirement.id.uuidString)
        #expect(match["parentId"] as? String == release.id.uuidString)
        #expect((match["snippet"] as? String)?.contains("Café Gate") == true)
        let path = try #require(match["ancestors"] as? [[String: String]])
        #expect(path.compactMap { $0["id"] } == [root.id.uuidString, release.id.uuidString])
        let underAgent = try toolResult(
            await call("search_nodes", ["query": "cafe gate", "rootId": agent.id.uuidString]))
        #expect((underAgent["nodes"] as? [[String: Any]])?.isEmpty == true)
        let children = try toolResult(await call("list_nodes", ["parentId": release.id.uuidString]))
        #expect((children["nodes"] as? [[String: String]])?.compactMap { $0["id"] } == [requirement.id.uuidString])
        let roots = try toolResult(await call("list_nodes", ["parentId": NSNull()]))
        #expect((roots["nodes"] as? [[String: String]])?.compactMap { $0["id"] } == [root.id.uuidString])

        var nextPage: [String: Any] = ["nodeId": requirement.id.uuidString]
        var firstCursor: String?
        var read = ""
        for _ in 0..<4 {
            let page = try toolResult(await call("get_node", nextPage))
            read += try #require(page["text"] as? String)
            if page["hasMore"] as? Bool == false { break }
            let cursor = try #require(page["nextCursor"] as? String)
            if firstCursor == nil { firstCursor = cursor }
            nextPage = ["cursor": cursor]
        }
        #expect(read.utf8.elementsEqual(longText.utf8))

        let otherNode = try #require(another.roots.first).id
        let deniedRead = try await call("get_node", ["nodeId": otherNode.uuidString])
        #expect((deniedRead["result"] as? [String: Any])?["isError"] as? Bool == true)
        let deniedWrite = try await call(
            "create_node", ["parentId": otherNode.uuidString, "text": "Cross-board", "operationId": "other"])
        #expect((deniedWrite["result"] as? [String: Any])?["isError"] as? Bool == true)
        let change: [String: Any] = [
            "nodeId": requirement.id.uuidString, "text": "Updated acceptance criteria",
            "operationId": "update", "expectedRevision": session.revision,
        ]
        let editToken = workspace.beginEditing(nodeID: requirement.id, boardID: board.id, commit: {})
        let deniedDraft = try await call("update_node", change)
        #expect((deniedDraft["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(session.agentEditedTopics[requirement.id] == nil)
        workspace.endEditing(nodeID: requirement.id, boardID: board.id, token: editToken)
        let updated = try toolResult(await call("update_node", change))
        #expect(updated["nodeId"] as? String == requirement.id.uuidString)
        #expect(session.agentEditedTopics[requirement.id] != nil)
        #expect(await disk.snapshot().boards[0].nodes[requirement.id]?.text == "Updated acceptance criteria")
        let staleTextPage = try await call("get_node", ["cursor": try #require(firstCursor)])
        #expect((staleTextPage["result"] as? [String: Any])?["isError"] as? Bool == true)
        session.undo()
        #expect(session.board.nodes[requirement.id]?.text == longText)
        #expect(session.agentEditedTopics[requirement.id] == nil && session.agentEditNotice == nil)
        var staleChange = change
        staleChange["operationId"] = "stale"
        let deniedRevision = try await call("update_node", staleChange)
        #expect((deniedRevision["result"] as? [String: Any])?["isError"] as? Bool == true)

        let rootTitle = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": root.id.uuidString, "field": "description", "text": "Release notes for this project",
                    "operationId": "project-notes", "expectedRevision": session.revision,
                ]))
        #expect(rootTitle["nodeId"] as? String == root.id.uuidString)
        let notes = try toolResult(await call("get_node", ["nodeId": root.id.uuidString, "field": "description"]))
        #expect(notes["text"] as? String == "Release notes for this project")
        let conversation = try toolResult(await call("get_node", ["field": "task"]))
        #expect(conversation["text"] as? String == original.task)
        #expect(conversation["editableFields"] as? [String] == ["progress", "name"])
        let taskRevision = session.revision
        let taskLayout = session.layoutRevision
        let deniedTask = try await call(
            "update_node",
            [
                "nodeId": agent.id.uuidString, "field": "task", "text": "Replacement task",
                "operationId": "replace-initial-task", "expectedRevision": taskRevision,
            ])
        #expect((deniedTask["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(session.revision == taskRevision)
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": agent.id.uuidString, "text": "Added release notes",
                    "operationId": "update-my-progress", "expectedRevision": taskRevision,
                ]))
        let progress = try toolResult(await call("get_node", ["field": "progress"]))
        #expect(progress["text"] as? String == "Added release notes")
        #expect(session.revision > taskRevision)
        #expect(session.layoutRevision == taskLayout)
        #expect(try toolResult(await call("get_node", ["field": "task"]))["text"] as? String == original.task)

        let draft = try toolResult(
            await call(
                "create_node",
                [
                    "parentId": NSNull(), "kind": "agent", "text": "Follow up",
                    "operationId": "add-draft", "expectedRevision": session.revision,
                ]))
        let draftID = try #require((draft["nodeId"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(session.board.roots.last?.id == draftID)
        #expect(session.board.nodes[draftID]?.content.isDraft == true)
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": draftID.uuidString, "field": "task", "text": "Review the release with QA",
                    "operationId": "edit-draft-task", "expectedRevision": session.revision,
                ]))
        let draftTask = try toolResult(await call("get_node", ["nodeId": draftID.uuidString, "field": "task"]))
        #expect(draftTask["text"] as? String == "Review the release with QA")
        session.undo()
        session.undo()
        #expect(session.board.nodes[draftID] == nil)

        let branchRevision = session.revision
        for branch in ["release..next", "HEAD"] {
            let invalid = try await call(
                "create_node",
                [
                    "parentId": root.id.uuidString, "kind": "worktree", "text": branch,
                    "operationId": "bad-branch-\(branch)", "expectedRevision": branchRevision,
                ])
            let error = try #require(invalid["result"] as? [String: Any])
            #expect(error["isError"] as? Bool == true)
            #expect((error["content"] as? [[String: String]])?.first?["text"]?.contains("Git branch") == true)
            #expect(session.revision == branchRevision)
        }
        let branchDraft = try toolResult(
            await call(
                "create_node",
                [
                    "parentId": root.id.uuidString, "kind": "worktree", "text": " release/next ",
                    "operationId": "valid-branch", "expectedRevision": branchRevision,
                ]))
        let branchID = try #require(branchDraft["nodeId"] as? String)
        let draftRevision = session.revision
        let badEdit = try await call(
            "update_node",
            [
                "nodeId": branchID, "field": "branch", "text": "feature//next",
                "operationId": "invalid-branch-edit", "expectedRevision": draftRevision,
            ])
        #expect((badEdit["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(session.revision == draftRevision)
        let branch = try toolResult(await call("get_node", ["nodeId": branchID, "field": "branch"]))
        #expect(branch["text"] as? String == "release/next")
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": branchID, "field": "branch", "text": "",
                    "operationId": "automatic-branch", "expectedRevision": session.revision,
                ]))
        let blankBranch = try toolResult(await call("get_node", ["nodeId": branchID, "field": "branch"]))
        #expect(blankBranch["text"] as? String == "")
        session.undo()
        session.undo()

        let moved = try toolResult(
            await call(
                "move_node",
                [
                    "nodeId": requirement.id.uuidString, "parentId": root.id.uuidString, "index": 0,
                    "operationId": "move", "expectedRevision": session.revision,
                ]))
        #expect(moved["nodeId"] as? String == requirement.id.uuidString)
        #expect(session.board.nodes[root.id]?.children.first == requirement.id)
        #expect(session.agentEditedTopics[requirement.id] != nil)
        let removed = try toolResult(
            await call(
                "delete_node",
                [
                    "nodeId": requirement.id.uuidString, "operationId": "delete", "expectedRevision": session.revision,
                ]))
        #expect(removed["nodeId"] as? String == requirement.id.uuidString)
        #expect(session.board.nodes[requirement.id] == nil)
        #expect(session.agentEditedTopics[requirement.id] == nil && session.agentEditNotice?.change == .removed)
        session.undo()
        #expect(session.board.nodes[requirement.id]?.text == longText)

        let busyBranch = try await call(
            "delete_node",
            [
                "nodeId": tree.id.uuidString, "operationId": "busy", "expectedRevision": session.revision,
            ])
        let denial = try #require(busyBranch["result"] as? [String: Any])
        #expect(denial["isError"] as? Bool == true)
        #expect((denial["content"] as? [[String: String]])?.first?["text"]?.contains("Stop the running") == true)
        #expect(session.board.nodes[agent.id] != nil)
        let other = fixture.home.appendingPathComponent("New branch")
        try fixture.git(["worktree", "add", "-b", "external", other.path, "HEAD"])
        let register = try await request(
            connection, token: token, method: "tools/call",
            params: [
                "name": "register_worktree",
                "arguments": ["directory": other.path, "operationId": "reg-1", "task": "Follow-up"],
            ])
        #expect(try toolResult(register)["requiresRebind"] as? Bool == true)
        #expect(try toolResult(register)["draftAgentId"] != nil)
        let registered = try toolResult(register)
        for key in ["worktreeId", "draftAgentId"] {
            let id = try #require((registered[key] as? String).flatMap(UUID.init(uuidString:)))
            #expect(session.agentEditedTopics[id] != nil)
        }
        #expect(session.board.context(above: agent.id).worktree?.directory == location.directory)
        #expect(await disk.snapshot().boards[0].nodes.count == 8)
        let noteResult = try toolResult(
            await call(
                "create_node",
                [
                    "kind": "note", "text": "# Release reminder", "operationId": "add-note",
                ]))
        let noteID = try #require((noteResult["nodeId"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(session.board.roots.contains { $0.id == noteID })
        let originalRevision = session.revision
        let rejectedNote = try await call(
            "create_node",
            [
                "kind": "note", "text": "Another note", "operationId": "bad-note-markers",
                "markers": ["tags": ["Bug"]],
            ])
        #expect((rejectedNote["result"] as? [String: Any])?["isError"] as? Bool == true)
        let rejectedPatch = try await call(
            "update_node",
            [
                "nodeId": noteID.uuidString, "operationId": "bad-note-update", "expectedRevision": originalRevision,
                "text": "Replacement", "markers": ["priority": "P0", "icons": ["star"]],
            ])
        #expect((rejectedPatch["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(session.revision == originalRevision)
        let note = try toolResult(await call("get_node", ["nodeId": noteID.uuidString, "field": "text"]))
        #expect(note["text"] as? String == "# Release reminder" && note["markers"] == nil)
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": noteID.uuidString, "operationId": "edit-note-text", "expectedRevision": originalRevision,
                    "text": "- [ ] Review /p1",
                ]))
        #expect(session.board.nodes[noteID]?.editableDocument.markdown == "- [ ] Review /p1")
        let richText = BlockDocument(blocks: [.init(runs: [.init("foo"), .init("bar", marks: .italic), .init("baz")])])
        let nativeNote = try #require(session.board.nodes[noteID]).withDocument(richText)
        session.apply(BoardEdit(nodes: [.init(id: noteID, node: nativeNote)]), named: "Edit Sticky Note")
        let formattedNote = try toolResult(await call("get_node", ["nodeId": noteID.uuidString, "field": "text"]))
        let markdown = try #require(formattedNote["text"] as? String)
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": noteID.uuidString, "operationId": "append-to-formatted-note",
                    "expectedRevision": session.revision, "text": markdown + "!",
                ]))
        #expect(
            session.board.nodes[noteID]?.editableDocument.blocks.first?.runs == [
                .init("foo"), .init("bar", marks: .italic), .init("baz!"),
            ])
        let newTopic = try toolResult(
            await call(
                "create_node",
                [
                    "kind": "text", "text": "Release plan markers", "operationId": "add-marked-topic",
                    "markers": ["priority": "P0", "icon": "star", "tags": ["缺陷", "Bug"]],
                ]))
        let topicID = try #require((newTopic["nodeId"] as? String).flatMap(UUID.init(uuidString:)))
        let topicFields = try toolResult(await call("get_node", ["nodeId": topicID.uuidString, "field": "text"]))
        #expect(topicFields["text"] as? String == "Release plan markers")
        let initialMarkers = try #require(topicFields["markers"] as? [String: Any])
        #expect(initialMarkers["tags"] as? [String] == ["bug"])
        #expect(initialMarkers["priority"] as? String == "P0")
        #expect(initialMarkers["icons"] as? [String] == ["star"])
        let markerPatch: [String: Any] = [
            "nodeId": topicID.uuidString, "operationId": "mark-release", "expectedRevision": session.revision,
            "markers": ["priority": "P2", "tags": ["Release team"], "icons": ["star", "tools", "star"]],
        ]
        _ = try toolResult(await call("update_node", markerPatch))
        let markerRevision = session.revision
        _ = try toolResult(await call("update_node", markerPatch))
        #expect(session.revision == markerRevision)
        let markedTopic = try toolResult(await call("get_node", ["nodeId": topicID.uuidString]))
        let markers = try #require(markedTopic["markers"] as? [String: Any])
        #expect(markers["priority"] as? String == "P2" && markers["icon"] as? String == "star")
        #expect(markers["icons"] as? [String] == ["star", "tools"])
        #expect(markers["tags"] as? [String] == ["Release team"])
        #expect(markedTopic["text"] as? String == "Release plan markers")
        for query in ["tag:release team", "icon:tools"] {
            let matches = try toolResult(await call("search_nodes", ["query": query]))
            #expect((matches["nodes"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == [topicID.uuidString])
        }
        let rejected = try await call(
            "update_node",
            [
                "nodeId": agent.id.uuidString, "operationId": "bad-resource-icon", "expectedRevision": markerRevision,
                "markers": ["priority": "P1", "icons": ["star", "pin"]],
            ])
        #expect((rejected["result"] as? [String: Any])?["isError"] as? Bool == true)
        let conflicting = try await call(
            "update_node",
            [
                "nodeId": topicID.uuidString, "operationId": "conflict", "expectedRevision": markerRevision,
                "markers": ["icon": "pin", "icons": ["star", "pin"]],
            ])
        #expect((conflicting["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(session.revision == markerRevision)
        _ = try toolResult(
            await call(
                "update_node",
                [
                    "nodeId": topicID.uuidString, "operationId": "clear-icons", "expectedRevision": markerRevision,
                    "markers": ["icons": [String]()],
                ]))
        #expect(session.board.nodes[topicID]?.markers.icons == [])
        session.undo()
        #expect(session.board.nodes[topicID]?.markers.icons == [.star, .tools])
        session.undo()
        #expect(session.board.nodes[topicID]?.markers.priority == .p0)
        #expect(session.board.nodes[topicID]?.markers.icons == [.star])
        let nestedNote = try await call(
            "create_node",
            [
                "kind": "note", "parentId": agent.id.uuidString, "text": "Nested", "operationId": "nest-note",
            ])
        #expect((nestedNote["result"] as? [String: Any])?["isError"] as? Bool == true)
        try await workspace.interruptAllAgents()
        let ended = try await request(connection, token: token, method: "tools/list")
        #expect(ended["error"] != nil)
        #expect(
            try String(contentsOf: commands, encoding: .utf8).split(whereSeparator: \.isNewline) == ["add", "remove"])
    }

    @Test func revokedMapGrantCannotFinishPendingWriteWhileRunStillLooksActive() async throws {
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let git = GitWorkspace()
        var project = ProjectTopic()
        project.location = try await git.project(at: fixture.repository.path)
        let root = MapNode(content: .project(project))
        let agent = MapNode(content: .agent(AgentTopic(task: "Work on the board")))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(agent, parent: root.id)).edit)
        let workspace = WorkspaceStore(disk: LaunchTestDisk(directory: fixture.data, board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let run = mapRun(on: board, for: agent)
        let token = UUID().uuidString
        let grant = MCPGrant(run: run)
        workspace.mcpGrants[token] = grant
        workspace.agentRuns[run.address] = run

        // Hold the Git actor so the requested change has passed authorization but cannot apply yet.
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let gitActor = workspace.git
        let busy = Task.detached {
            await holdGit(gitActor) { _ in
                entered.signal()
                _ = gate.wait(timeout: .now() + 3)
            }
        }
        defer { gate.signal() }
        try await waitUntil { semaphoreWasSignaled(entered) }
        let pending = Task { () throws -> String in
            let response = try await workspaceMapCall(
                workspace, token: token, name: "create_node",
                arguments: [
                    "kind": "worktree", "parentId": root.id.uuidString, "text": "release/next",
                    "operationId": "pending-branch",
                ])
            let result = try #require(response["result"] as? [String: Any])
            #expect(result["isError"] as? Bool == true)
            return try #require((result["content"] as? [[String: String]])?.first?["text"])
        }
        try await waitUntil { grant.pending.contains("pending-branch") }
        workspace.releaseMCP(for: run)
        #expect(workspace.agentRuns[run.address]?.state == .running)
        gate.signal()
        await busy.value
        #expect(try await pending.value.contains("session has ended"))
        #expect(session.revision == 0)
        #expect(session.board.nodes.count == 2)
    }

    @Test func mapPagesContinueInOrderAndRejectStaleVersions() async throws {
        let root = MapNode(text: "Release root")
        var topic = AgentTopic(task: "Find pages", cli: .codex)
        topic.isConfigured = true
        let agent = MapNode(content: .agent(topic))
        let decoy = MapNode(text: "Release outside the chosen root")
        let children = (1...53).map { MapNode(text: $0.isMultiple(of: 3) ? "Release \($0)" : "Other \($0)") }
        let nested = MapNode(text: "Release nested")
        let last = MapNode(text: "Other nested")
        var board = MindMapBoard(root: root)
        var binding = ProjectTopic()
        binding.location = ProjectLocation(
            directory: mapCheckout.directory, gitCommonDirectory: mapCheckout.gitCommonDirectory)
        let project = MapNode(content: .project(binding))
        let worktree = MapNode(content: .worktree(WorktreeTopic(location: mapCheckout)))
        let nodes: [(MapNode, UUID?)] = [(project, nil), (worktree, project.id), (agent, worktree.id), (decoy, nil)]
        for (node, parent) in nodes + children.map({ ($0, root.id) }) + [
            (nested, children[23].id), (last, children[23].id),
        ] {
            board.apply(try #require(board.inserting(node, parent: parent)).edit)
        }
        let workspace = WorkspaceStore(disk: MemoryWorkspaceDisk(board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        let run = mapRun(on: board, for: agent)
        let token = UUID().uuidString
        workspace.agentRuns[run.address] = run
        workspace.mcpGrants[token] = MCPGrant(run: run)
        func read(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
            try await workspaceMapCall(workspace, token: token, name: name, arguments: arguments)
        }
        func ids(_ page: [String: Any]) throws -> [String] {
            try #require(page["nodes"] as? [[String: Any]]).map { try #require($0["id"] as? String) }
        }

        let first = try toolResult(await read("search_nodes", ["query": "release", "rootId": root.id.uuidString]))
        let cursor = try #require(first["nextCursor"] as? String)
        #expect(try ids(first).count == 8)
        let second = try toolResult(await read("search_nodes", ["cursor": cursor]))
        #expect(try ids(second).count == 8)
        let third = try toolResult(
            await read("search_nodes", ["cursor": try #require(second["nextCursor"] as? String)]))
        #expect(third["hasMore"] as? Bool == false)
        let expected =
            [root.id]
            + children.enumerated().flatMap { index, node -> [UUID] in
                guard (index + 1).isMultiple(of: 3) else { return [] }
                return index == 23 ? [node.id, nested.id] : [node.id]
            }
        #expect(try ids(first) + ids(second) + ids(third) == expected.map(\.uuidString))

        let firstList = try toolResult(await read("list_nodes", ["parentId": root.id.uuidString]))
        let listCursor = try #require(firstList["nextCursor"] as? String)
        let secondList = try toolResult(await read("list_nodes", ["cursor": listCursor]))
        #expect(secondList["hasMore"] as? Bool == false)
        #expect(try ids(firstList) + ids(secondList) == children.map(\.id.uuidString))
        let wrongTool = try await read("list_nodes", ["cursor": cursor])
        #expect((wrongTool["result"] as? [String: Any])?["isError"] as? Bool == true)

        let userEdit = try #require(session.board.replacingText(children[0].id, with: "Release added first"))
        try #require(session.apply(userEdit, named: "User Edit"))
        for (tool, token) in [("search_nodes", cursor), ("list_nodes", listCursor)] {
            let stale = try await read(tool, ["cursor": token])
            #expect((stale["result"] as? [String: Any])?["isError"] as? Bool == true)
        }
    }

    @Test func codexUsesTheBoundWorktreeAndARevocableMapConnection() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let executable = try fixture.cliStub(
            "test-codex",
            #"""
            #!/bin/sh
            id=0189aaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa
            if [ "$1" = app-server ]; then
                transcript="$PWD/codex-session.jsonl"
                while IFS= read -r line; do
                    case "$line" in
                        *'"initialize"'*) printf '{"id":1,"result":{}}\n' ;;
                        *'"thread/start"'*)
                            printf '{"id":2,"result":{"thread":{"id":"%s","path":"%s"}}}\n' "$id" "$transcript"
                            ;;
                        *'"thread/name/set"'*) touch "$transcript"; printf '{"id":3,"result":{}}\n' ;;
                        *'"thread/read"'*)
                            printf '{"id":2,"result":{"thread":{"id":"%s","path":"%s"}}}\n' "$id" "$transcript"
                            ;;
                    esac
                done
                exit 0
            fi
            test -t 0 || exit 21
            [ -S "$MINDMAP_MCP_SOCKET" ] && [ -n "$MINDMAP_MCP_TOKEN" ] || exit 22
            [ "$1" = -c ] && [ "$3" = --no-daemon ] || exit 23
            case "$2" in mcp_servers.mindmap_ade=*--mindmap-mcp*) ;; *) exit 24 ;; esac
            [ "$4" = resume ] && [ "$5" = "$id" ] || exit 25
            pwd -P > codex-directory
            exec /bin/sleep 30
            """#)
        let checkout = fixture.home.appendingPathComponent("Codex Worktree")
        try fixture.git(["worktree", "add", "-b", "codex-test", checkout.path, "HEAD"])
        let git = GitWorkspace()
        var project = ProjectTopic()
        project.location = try await git.project(at: fixture.repository.path)
        let location = try await git.existing(checkout.path, in: try #require(project.location))
        let root = MapNode(content: .project(project))
        let tree = MapNode(content: .worktree(WorktreeTopic(location: location)))
        let topic = AgentTopic(cli: .codex)
        let agent = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(agent, parent: tree.id)).edit)
        let disk = LaunchTestDisk(directory: fixture.data, board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let address = NodeAddress(boardID: board.id, nodeID: agent.id)

        let detectCLI: @MainActor (AgentCLIKind) async -> AgentCLI.Executable? = { cli in
            cli == .codex ? .init(path: executable.path, supportsNoDaemon: true, supportsSessionIntegration: true) : nil
        }
        try await workspace.launchAgent(topic, at: address, detectCLI: detectCLI)
        defer { workspace.stopAgent(at: address) }
        let marker = checkout.appendingPathComponent("codex-directory")
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        let directory = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(URL(fileURLWithPath: directory).resolvingSymlinksInPath().path == location.directory)
        let token = try #require(workspace.mcpGrants.keys.first)
        let connection = try #require(workspace.mcpListener).path
        let tools = try await request(connection, token: token, method: "tools/list")
        #expect(tools["result"] != nil)
        try await workspace.interruptAllAgents()
        let ended = try await request(connection, token: token, method: "tools/list")
        #expect(ended["error"] != nil)

        try await workspace.flush()
        let archive = try JSONDecoder().decode(
            WorkspaceArchive.self, from: JSONEncoder().encode(await disk.snapshot()))
        guard case .agent(let saved) = archive.boards.first?.nodes[agent.id]?.content else {
            Issue.record("The saved board lost its Agent node.")
            return
        }
        #expect(saved.cli == .codex)
        let run = try #require(archive.agentRuns?.first)
        #expect(run.cli == .codex)
        #expect(run.state == .interrupted)
        #expect(run.conversationID == UUID(uuidString: "0189aaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"))
        try FileManager.default.removeItem(at: marker)
        let restored = WorkspaceStore(disk: disk)
        await restored.loadIfNeeded()
        try await restored.resumeAgent(at: address, detectCLI: detectCLI)
        defer { restored.stopAgent(at: address) }
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        #expect(restored.agentRuns[address]?.conversationID == run.conversationID)
        #expect(restored.agentRuns[address]?.id != run.id)
        try await restored.interruptAllAgents()
    }

    @Test func codexStartsAndRecordsWhenConversationRecoveryIsUnavailable() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let executable = try fixture.cliStub(
            "test-codex",
            """
            #!/bin/sh
            if [ "$1" = app-server ]; then exit 1; fi
            exec /bin/sleep 30
            """)
        let git = GitWorkspace()
        var project = ProjectTopic()
        let projectLocation = try await git.project(at: fixture.repository.path)
        project.location = projectLocation
        let location = try await git.existing(fixture.repository.path, in: projectLocation)
        let root = MapNode(content: .project(project))
        let tree = MapNode(content: .worktree(WorktreeTopic(location: location)))
        let topic = AgentTopic(cli: .codex)
        let agent = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(agent, parent: tree.id)).edit)
        let disk = LaunchTestDisk(directory: fixture.data, board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let address = NodeAddress(boardID: board.id, nodeID: agent.id)

        try await workspace.launchAgent(topic, at: address) { _ in
            .init(path: executable.path, supportsSessionIntegration: true)
        }
        defer { workspace.stopAgent(at: address) }
        #expect(workspace.agentRuns[address]?.state == .running)
        #expect(workspace.savedConversation(at: address) == nil)
        let message = try #require(workspace.agentRuns[address]?.conversationRecoveryError)
        #expect(!message.isEmpty)
        try await workspace.interruptAllAgents()
        try await workspace.flush()
        let archive = try JSONDecoder().decode(
            WorkspaceArchive.self, from: JSONEncoder().encode(await disk.snapshot()))
        #expect(archive.agentRuns?.first?.conversationRecoveryError == message)
    }

    @Test func agentRecoveryRestoresThePaneAndRequiresConfirmationAfterASwitch() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let id = try #require(UUID(uuidString: "4f371e83-3a27-4474-b85d-2fd93212a841"))
        let executable = try fixture.commandCodeStub(
            #"""
            id=4f371e83-3a27-4474-b85d-2fd93212a841
            printf '%s' "$id" > "$MINDMAP_AGENT_SESSION_FILE"
            if [ "$4" = --session ]; then
                [ "$5" = "$id" ] && [ "$#" = 5 ] || exit 25
                echo "Original conversation resumed"
                echo "$id" > resumed
            else
                [ "$4" = -- ] && [ "$#" = 5 ] || exit 26
                echo "Output from the original terminal"
                echo "$id" > started
            fi
            exec /bin/sleep 30
            """#)
        let git = GitWorkspace()
        var project = ProjectTopic()
        let binding = try await git.project(at: fixture.repository.path)
        project.location = binding
        let root = MapNode(content: .project(project))
        let checkout = fixture.home.appendingPathComponent("Recoverable Worktree")
        try fixture.git(["worktree", "add", "-b", "recovery", checkout.path, "HEAD"])
        let location = try await git.existing(checkout.path, in: binding)
        let tree = MapNode(content: .worktree(WorktreeTopic(location: location)))
        let topic = AgentTopic(task: "Initial prompt")
        let node = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(node, parent: tree.id)).edit)

        let disk = LaunchTestDisk(directory: fixture.data, board: board)
        let workspace = WorkspaceStore(disk: disk)
        await workspace.loadIfNeeded()
        let address = NodeAddress(boardID: board.id, nodeID: node.id)
        let detectCLI: @MainActor (AgentCLIKind) async -> AgentCLI.Executable? = { _ in
            .init(path: executable.path, supportsSessionIntegration: true)
        }
        try await workspace.launchAgent(topic, at: address, detectCLI: detectCLI)
        defer { workspace.stopAgent(at: address) }
        try await waitUntil { FileManager.default.fileExists(atPath: checkout.appendingPathComponent("started").path) }
        let camera = MapCamera(scale: 1.5, translation: CGPoint(x: 24, y: 52))
        workspace.rememberCamera(camera, for: board.id)
        workspace.rememberSelection([node.id], for: board.id)
        workspace.select(board.id)
        let actions = EditorActions()
        actions.workspace = workspace
        actions.showTerminal(at: address)
        actions.resizeTerminal(to: 0.43)
        try await workspace.interruptAllAgents()
        try await workspace.flush()

        let obsoleteRunID = UUID()
        try await workspace.agentFiles.saveSnapshot(Data("Obsolete output".utf8), for: obsoleteRunID)
        let restored = WorkspaceStore(disk: disk)
        await restored.loadIfNeeded()
        let restoredActions = EditorActions()
        restoredActions.workspace = restored
        restoredActions.restoreTerminalPane()
        #expect(restored.lastSelectedBoardID == board.id)
        #expect(restored.cameras[board.id] == camera)
        #expect(restored.selections[board.id] == [node.id])
        #expect(restoredActions.terminalAddress == address)
        #expect(restoredActions.terminalWidthShare == 0.43)
        let run = try #require(restored.agentRuns[address])
        #expect(run.state == .interrupted)
        #expect(run.conversationID == id)
        #expect(await restored.agentFiles.snapshot(for: run.id) == "Output from the original terminal")
        #expect(await restored.agentFiles.snapshot(for: obsoleteRunID) == nil)

        let secondWindow = EditorActions()
        secondWindow.workspace = restored
        secondWindow.restoreTerminalPane()
        #expect(secondWindow.terminalAddress == nil)
        restoredActions.detachTerminal()
        restored.releaseAgentPane(from: restoredActions.windowID)
        secondWindow.restoreTerminalPane()
        #expect(secondWindow.terminalAddress == address)
        #expect(secondWindow.terminalWidthShare == 0.43)

        await disk.rejectLaunchSave(true)
        await #expect(throws: CocoaError.self) {
            try await restored.launchAgent(topic, at: address, detectCLI: detectCLI)
        }
        await disk.rejectLaunchSave(false)
        #expect(restored.agentRuns[address] == run)
        #expect(await restored.agentFiles.snapshot(for: run.id) == "Output from the original terminal")

        try fixture.git(["-C", checkout.path, "switch", "-c", "switched"])
        let switched = "refs/heads/switched"
        await #expect(throws: AgentRecoveryIssue.checkoutChanged(previous: "refs/heads/recovery", current: switched)) {
            try await restored.resumeAgent(at: address, detectCLI: detectCLI)
        }
        #expect(restored.terminals[address] == nil)
        try await restored.resumeAgent(at: address, confirmedCheckout: switched, detectCLI: detectCLI)
        defer { restored.stopAgent(at: address) }
        let marker = checkout.appendingPathComponent("resumed")
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        #expect(restored.agentRuns[address]?.conversationID == id)
        #expect(restored.agentRuns[address]?.previousSnapshotID == run.id)
        #expect(restored.agentRuns[address]?.checkout == switched)

        restored.stopAgent(at: address)
        try await restored.interruptAllAgents()
        try await restored.flush()
        let stopped = WorkspaceStore(disk: disk)
        await stopped.loadIfNeeded()
        defer { stopped.stopAgent(at: address) }
        let stoppedRun = try #require(stopped.agentRuns[address])
        let stoppedActions = EditorActions()
        stoppedActions.workspace = stopped
        stoppedActions.showTerminal(at: address)
        #expect(stoppedActions.terminalAddress == address)
        #expect(stopped.agentRuns[address]?.state == .stopped)
        #expect(stopped.terminals[address] == nil)
        #expect(await stopped.agentFiles.snapshot(for: stoppedRun.id) == "Original conversation resumed")

        try fixture.git(["worktree", "remove", "--force", checkout.path])
        await #expect(throws: WorkspaceIssue.self) {
            try await stopped.resumeAgent(at: address, detectCLI: detectCLI)
        }
        await #expect(throws: WorkspaceIssue.self) {
            try await stopped.openAgentShell(at: address, owner: UUID())
        }
        #expect(stopped.agentRuns[address]?.id == stoppedRun.id)
        #expect(await stopped.agentFiles.snapshot(for: stoppedRun.id) == "Original conversation resumed")

        try fixture.git(["worktree", "add", checkout.path, "switched"])
        let replacement = try await git.agentCheckout(checkout.path, in: binding)
        #expect(replacement.location.directory == stoppedRun.directory)
        #expect(replacement.location.branch == "switched")
        #expect(replacement.identity != stoppedRun.worktreeIdentity)
        await #expect(throws: WorkspaceIssue.self) {
            try await stopped.resumeAgent(at: address, detectCLI: detectCLI)
        }
        #expect(stopped.agentRuns[address]?.id == stoppedRun.id)
        #expect(stopped.terminals[address] == nil)
    }

    @Test func gitChangesSnapshotReadsWorkingTreeDiffsAndCommitsSinceBase() async throws {
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let author = [
            "-c", "user.name=Mindmap Tests", "-c", "user.email=qa@example.invalid", "-c", "commit.gpgsign=false",
        ]
        let baseFile = fixture.repository.appendingPathComponent("Sources/hello world.txt")
        try FileManager.default.createDirectory(
            at: baseFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "line 1\nline 2\nline 3\n".write(to: baseFile, atomically: true, encoding: .utf8)
        let removedFile = fixture.repository.appendingPathComponent("old.txt")
        try "remove me\n".write(to: removedFile, atomically: true, encoding: .utf8)
        try fixture.git(["add", "."])
        try fixture.git(author + ["commit", "-m", "Add initial files"])
        let baseCommit = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Commit a change after baseCommit.
        let committedFile = fixture.repository.appendingPathComponent("Sources/feature.swift")
        try "let answer = 42\nprint(answer)\n".write(to: committedFile, atomically: true, encoding: .utf8)
        try fixture.git(["add", "Sources/feature.swift"])
        try fixture.git(author + ["commit", "-m", "Add feature module"])

        // Create staged, unstaged, deleted, untracked text, and untracked binary working-tree changes.
        try "line 1\nline 2 updated\nline 3\nline 4\n".write(to: baseFile, atomically: true, encoding: .utf8)
        try fixture.git(["add", "Sources/hello world.txt"])
        try "line 1\nline 2 updated\nline 3\nline 4\nline 5 unstaged\n".write(
            to: baseFile, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: removedFile)
        let untracked = fixture.repository.appendingPathComponent("notes 中文.md")
        try "# Notes\nSecond line\n".write(to: untracked, atomically: true, encoding: .utf8)
        let binary = fixture.repository.appendingPathComponent("asset.bin")
        try Data([0x00, 0x01, 0x02, 0xFF]).write(to: binary)

        let git = GitWorkspace()
        let snapshot = try await git.changesSnapshot(in: fixture.repository.path, baseCommit: baseCommit)
        #expect(snapshot.branchLabel == "main")
        #expect(snapshot.commits.count == 1)
        #expect(snapshot.commits.first?.subject == "Add feature module")
        #expect(snapshot.commits.first?.fileCount == 1)
        #expect(snapshot.commits.first?.additions == 2)

        let staged = try #require(
            snapshot.files.first { $0.section == .staged && $0.path == "Sources/hello world.txt" })
        #expect(staged.status == .modified)
        #expect(staged.directoryPath == "Sources")
        #expect(staged.additions == 2)
        #expect(staged.deletions == 1)

        let unstaged = try #require(
            snapshot.files.first { $0.section == .unstaged && $0.path == "Sources/hello world.txt" })
        #expect(unstaged.status == .modified)
        #expect(unstaged.additions == 1)
        #expect(unstaged.deletions == 0)

        let deleted = try #require(snapshot.files.first { $0.section == .unstaged && $0.path == "old.txt" })
        #expect(deleted.status == .deleted)
        #expect(deleted.deletions == 1)

        let untrackedText = try #require(
            snapshot.files.first { $0.section == .untracked && $0.path == "notes 中文.md" })
        #expect(untrackedText.additions == 2)
        #expect(!untrackedText.isBinary)

        let untrackedBinary = try #require(snapshot.files.first { $0.section == .untracked && $0.path == "asset.bin" })
        #expect(untrackedBinary.isBinary)
        #expect(snapshot.cardDetail.hasPrefix("4 files"))

        let stagedDiff = try await git.workingTreeDiff(for: staged, in: fixture.repository.path)
        #expect(stagedDiff.lines.contains { $0.kind == .addition && $0.text == "line 2 updated" })
        #expect(stagedDiff.lines.contains { $0.kind == .deletion && $0.text == "line 2" })

        let untrackedDiff = try await git.workingTreeDiff(for: untrackedText, in: fixture.repository.path)
        #expect(untrackedDiff.lines.map(\.text) == ["# Notes", "Second line"])
        #expect(untrackedDiff.lines.allSatisfy { $0.kind == .addition })

        let binaryDiff = try await git.workingTreeDiff(for: untrackedBinary, in: fixture.repository.path)
        #expect(binaryDiff.isBinary)

        let commit = try #require(snapshot.commits.first)
        let commitFiles = try await git.commitFiles(for: commit.hash, in: fixture.repository.path)
        #expect(commitFiles.count == 1)
        let commitFile = try #require(commitFiles.first)
        #expect(commitFile.path == "Sources/feature.swift")
        #expect(commitFile.status == .added)
        let commitDiff = try await git.commitFileDiff(
            commit: commit.hash, file: commitFile, in: fixture.repository.path)
        #expect(commitDiff.lines.contains { $0.kind == .addition && $0.text == "let answer = 42" })
    }

    @Test func registerGitChangesTracksExternalRepositoriesAndWorktreesWithDeduplication() async throws {
        let primary = try ScratchRepository()
        defer { primary.cleanUp() }
        let secondary = try ScratchRepository()
        defer { secondary.cleanUp() }
        let nonGit = primary.home.appendingPathComponent("Plain Folder")
        try FileManager.default.createDirectory(at: nonGit, withIntermediateDirectories: true)
        let secondarySubdir = secondary.repository.appendingPathComponent("Packages/API")
        try FileManager.default.createDirectory(at: secondarySubdir, withIntermediateDirectories: true)
        let siblingWorktree = primary.home.appendingPathComponent("Sibling Checkout")
        try primary.git(["worktree", "add", "-b", "sibling-branch", siblingWorktree.path, "HEAD"])

        let git = GitWorkspace()
        var project = ProjectTopic()
        let projectLocation = try await git.project(at: primary.repository.path)
        project.location = projectLocation
        let worktreeLocation = try await git.existing(primary.repository.path, in: projectLocation)
        var secondaryProject = ProjectTopic()
        secondaryProject.location = try await git.project(at: secondary.repository.path)

        let root = MapNode(content: .project(project))
        let otherRoot = MapNode(content: .project(secondaryProject))
        let tree = MapNode(content: .worktree(WorktreeTopic(location: worktreeLocation)))
        var agentTopic = AgentTopic(task: "Cross-repo task", cli: .codex)
        agentTopic.isConfigured = true
        let agent = MapNode(content: .agent(agentTopic))
        let defaultChanges = MapNode(content: .gitChanges(GitChangesTopic(baseCommit: worktreeLocation.commit)))

        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(otherRoot, parent: nil, position: CGPoint(x: 0, y: 200))).edit)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(defaultChanges, parent: tree.id, at: 0)).edit)
        board.apply(try #require(board.inserting(agent, parent: tree.id)).edit)

        let workspace = WorkspaceStore(disk: LaunchTestDisk(directory: primary.data, board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        var run = AgentRun(
            address: NodeAddress(boardID: board.id, nodeID: agent.id), worktree: worktreeLocation, cli: .codex,
            executable: "/usr/bin/true")
        run.state = .running
        let token = UUID().uuidString
        workspace.agentRuns[run.address] = run
        workspace.mcpGrants[token] = MCPGrant(run: run)

        func call(_ arguments: [String: Any]) async throws -> [String: Any] {
            try await workspaceMapCall(workspace, token: token, name: "register_git_changes", arguments: arguments)
        }

        // Known board repos not yet tracked under this Worktree should include the secondary project.
        let candidatesBefore = workspace.untrackedKnownGitDirectories(for: tree.id, in: session.board)
        #expect(candidatesBefore.map(\.directory) == [secondaryProject.location?.directory])

        // Non-Git directory is rejected cleanly.
        let denied = try await call(["directory": nonGit.path, "operationId": "bad-dir"])
        #expect((denied["result"] as? [String: Any])?["isError"] as? Bool == true)

        // Clean primary & secondary repos do not create empty Git Changes cards.
        let cleanSecondary = try toolResult(
            await call(["directory": secondarySubdir.path, "operationId": "clean-ext"]))
        #expect(cleanSecondary["hasChanges"] as? Bool == false)
        #expect(cleanSecondary["nodeId"] == nil)
        #expect(session.board.nodes[tree.id]?.children == [defaultChanges.id, agent.id])

        // Introduce actual changes in primary, secondary, and sibling worktree.
        try "primary edit\n".write(
            to: primary.repository.appendingPathComponent("primary.txt"), atomically: true, encoding: .utf8)
        try "secondary edit\n".write(
            to: secondarySubdir.appendingPathComponent("api.swift"), atomically: true, encoding: .utf8)
        try "sibling edit\n".write(
            to: siblingWorktree.appendingPathComponent("sibling.txt"), atomically: true, encoding: .utf8)

        // Calling register_git_changes with the Agent's own worktree reuses the Worktree's default card.
        let same = try toolResult(await call(["directory": worktreeLocation.directory, "operationId": "same-dir"]))
        #expect(same["alreadyTracked"] as? Bool == true)
        #expect(same["hasChanges"] as? Bool == true)
        #expect(same["nodeId"] as? String == defaultChanges.id.uuidString)

        // Passing a subdirectory inside another Git repo normalizes to the repo root, attaches under the Worktree
        // right before its Agents, and highlights the new node.
        let external = try toolResult(await call(["directory": secondarySubdir.path, "operationId": "ext-1"]))
        #expect(external["alreadyTracked"] as? Bool == false)
        #expect(external["hasChanges"] as? Bool == true)
        let externalID = try #require((external["nodeId"] as? String).flatMap(UUID.init(uuidString:)))
        let canonicalSecondary = try #require(secondaryProject.location?.directory)
        #expect(external["directory"] as? String == canonicalSecondary)
        #expect(session.board.parents[externalID] == tree.id)
        #expect(session.board.nodes[tree.id]?.children == [defaultChanges.id, externalID, agent.id])
        #expect(session.agentEditedTopics[externalID] != nil)
        #expect(session.agentEditNotice?.change == .registeredGitChanges)
        #expect(session.board.nodes[externalID]?.title == secondary.repository.lastPathComponent)
        #expect(workspace.gitChangesTarget(for: externalID, in: session.board)?.directory == canonicalSecondary)

        // Calling again with a new operationId deduplicates and returns the same node.
        let duplicate = try toolResult(await call(["directory": canonicalSecondary, "operationId": "ext-dup"]))
        #expect(duplicate["alreadyTracked"] as? Bool == true)
        #expect(duplicate["nodeId"] as? String == externalID.uuidString)

        // Manual attach supports a dirty sibling worktree under the Worktree and deduplicates on repeat.
        let manual = try await workspace.attachGitChanges(directory: siblingWorktree.path, under: tree.id, in: session)
        #expect(manual.created)
        #expect(session.board.parents[manual.id] == tree.id)
        #expect(session.board.nodes[tree.id]?.children == [defaultChanges.id, externalID, manual.id, agent.id])
        #expect(session.board.nodes[manual.id]?.title == "Sibling Checkout")
        let manualRepeat = try await workspace.attachGitChanges(
            directory: siblingWorktree.path, under: tree.id, in: session)
        #expect(!manualRepeat.created)
        #expect(manualRepeat.id == manual.id)

        // External cards include branch name in their runtime subtitle.
        let siblingTarget = try #require(workspace.gitChangesTarget(for: manual.id, in: session.board))
        let siblingSnapshot = try await git.changesSnapshot(in: siblingTarget.directory, baseCommit: nil)
        workspace.recordGitChangesSnapshot(siblingSnapshot, for: siblingTarget)
        #expect(workspace.runtimeDetails(in: session.id)[manual.id] == "sibling-branch · 1 file · +1")

        // Untracked candidates no longer include the now-tracked secondary repo.
        #expect(workspace.untrackedKnownGitDirectories(for: tree.id, in: session.board).isEmpty)

        // Turning off Show Git Changes on the Worktree hides childless cards while preserving tracked external repos;
        // MCP registration while hidden also remembers new external repos; turning Show Git Changes back on restores
        // own + AI-registered + manually tracked dirty cards in order.
        let third = try ScratchRepository()
        defer { third.cleanUp() }
        try "third edit\n".write(
            to: third.repository.appendingPathComponent("third.txt"), atomically: true, encoding: .utf8)
        let canonicalThird = try await git.project(at: third.repository.path).directory
        let canonicalSibling = try await git.project(at: siblingWorktree.path).directory

        #expect(workspace.setWorktreeShowsGitChanges(false, for: tree.id, in: session))
        #expect(session.board.nodes[tree.id]?.children == [agent.id])
        let hiddenExisting = try toolResult(
            await call(["directory": secondarySubdir.path, "operationId": "ext-hidden"]))
        #expect(hiddenExisting["hidden"] as? Bool == true)
        #expect(hiddenExisting["nodeId"] == nil)
        let hiddenNew = try toolResult(await call(["directory": third.repository.path, "operationId": "ext-hidden-3"]))
        #expect(hiddenNew["hidden"] as? Bool == true)
        #expect(hiddenNew["nodeId"] == nil)
        #expect(session.board.nodes[tree.id]?.children == [agent.id])

        // Re-enabling Show Git Changes restores own worktree + all dirty tracked external repositories!
        #expect(workspace.setWorktreeShowsGitChanges(true, for: tree.id, in: session))
        await workspace.syncGitChanges(in: session)
        let restoredChildren = try #require(session.board.nodes[tree.id]?.children)
        #expect(restoredChildren.count == 5)
        #expect(restoredChildren.last == agent.id)
        let restoredDirs = restoredChildren.dropLast().compactMap {
            workspace.gitChangesTarget(for: $0, in: session.board)?.directory
        }
        #expect(
            restoredDirs == [
                worktreeLocation.directory, canonicalSecondary, canonicalSibling, canonicalThird,
            ])

        // Removing edits in an external repo hides its leaf card automatically, and editing it again restores it
        // without requiring a new register_git_changes call.
        try FileManager.default.removeItem(at: third.repository.appendingPathComponent("third.txt"))
        await workspace.syncGitChanges(in: session)
        #expect(!workspace.hasGitChanges(for: canonicalThird, under: tree.id, in: session.board))
        try "third edit again\n".write(
            to: third.repository.appendingPathComponent("third.txt"), atomically: true, encoding: .utf8)
        await workspace.syncGitChanges(in: session)
        #expect(workspace.hasGitChanges(for: canonicalThird, under: tree.id, in: session.board))
    }

    @Test func gitChangesNodeAppearsOnlyWhenChangesExistAndHidesWhenClean() async throws {
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let author = [
            "-c", "user.name=Mindmap Tests", "-c", "user.email=qa@example.invalid", "-c", "commit.gpgsign=false",
        ]
        let git = GitWorkspace()
        var project = ProjectTopic()
        let projectLocation = try await git.project(at: fixture.repository.path)
        project.location = projectLocation
        let worktreeLocation = try await git.existing(fixture.repository.path, in: projectLocation)
        let baseCommit = worktreeLocation.commit

        let root = MapNode(content: .project(project))
        let tree = MapNode(
            content: .worktree(WorktreeTopic(location: worktreeLocation, creationCommit: baseCommit)))
        var agentTopic = AgentTopic(task: "Watch changes")
        agentTopic.isConfigured = true
        let agentA = MapNode(content: .agent(agentTopic))
        let agentB = MapNode(content: .agent(agentTopic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(tree, parent: root.id)).edit)
        board.apply(try #require(board.inserting(agentA, parent: tree.id)).edit)
        board.apply(try #require(board.inserting(agentB, parent: tree.id)).edit)

        let workspace = WorkspaceStore(disk: LaunchTestDisk(directory: fixture.data, board: board))
        await workspace.loadIfNeeded()
        let session = try #require(workspace.boards.first)
        for id in [agentA.id, agentB.id] {
            let address = NodeAddress(boardID: board.id, nodeID: id)
            workspace.agentRuns[address] = AgentRun(
                address: address, worktree: worktreeLocation, cli: .commandCode, executable: "/usr/bin/true")
        }

        // 1. Clean worktree: no Git Changes node is created under the Worktree or either Agent.
        await workspace.syncGitChanges(in: session)
        #expect(session.board.nodes[tree.id]?.children == [agentA.id, agentB.id])
        #expect(session.board.nodes[agentA.id]?.children.isEmpty == true)
        #expect(session.board.nodes[agentB.id]?.children.isEmpty == true)

        // 2. Uncommitted edit appears: exactly ONE Git Changes node appears at index 0 under the Worktree,
        // shared by both Agents without duplication.
        let file = fixture.repository.appendingPathComponent("draft.txt")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        await workspace.syncGitChanges(in: session)
        let appearedID = try #require(session.board.nodes[tree.id]?.children.first)
        #expect(session.board.nodes[tree.id]?.children == [appearedID, agentA.id, agentB.id])
        #expect(session.board.nodes[appearedID]?.content.kind == .gitChanges)
        #expect(workspace.runtimeDetails(in: session.id)[appearedID] == "1 file · +1")

        // 3. Removing the edit makes the repo clean: childless Git Changes node hides automatically.
        try FileManager.default.removeItem(at: file)
        await workspace.syncGitChanges(in: session)
        #expect(session.board.nodes[appearedID] == nil)
        #expect(session.board.nodes[tree.id]?.children == [agentA.id, agentB.id])

        // 4. A commit ahead of baseCommit still counts as changes even with a clean working tree.
        try "committed\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "draft.txt"])
        try fixture.git(author + ["commit", "-m", "Add draft"])
        await workspace.syncGitChanges(in: session)
        let committedID = try #require(session.board.nodes[tree.id]?.children.first)
        #expect(session.board.nodes[committedID]?.content.kind == .gitChanges)
        #expect(workspace.runtimeDetails(in: session.id)[committedID] == "Clean · 1 commit")

        // 5. A Git Changes node with user child notes is preserved even if the repo returns to clean or toggle is off.
        let note = try #require(session.board.inserting(text: "Keep review note", parent: committedID))
        #expect(session.apply(note.edit, named: "Add Child"))
        try fixture.git(["reset", "--hard", baseCommit])
        await workspace.syncGitChanges(in: session)
        #expect(session.board.nodes[committedID] != nil)
        #expect(session.board.nodes[note.id] != nil)

        // 6. Toggling Show Git Changes OFF removes childless Git Changes and prevents background sync from showing it;
        // toggling back ON brings the single Worktree card back immediately on sync.
        #expect(session.apply(session.board.deleting([committedID]), named: "Delete"))
        try "dirty again\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(workspace.setWorktreeShowsGitChanges(false, for: tree.id, in: session))
        await workspace.syncGitChanges(in: session)
        #expect(session.board.nodes[tree.id]?.children == [agentA.id, agentB.id])

        #expect(workspace.setWorktreeShowsGitChanges(true, for: tree.id, in: session))
        await workspace.syncGitChanges(in: session)
        let restoredID = try #require(session.board.nodes[tree.id]?.children.first)
        #expect(session.board.nodes[restoredID]?.content.kind == .gitChanges)
        #expect(session.board.nodes[tree.id]?.children == [restoredID, agentA.id, agentB.id])
    }

    @Test func terminalOutputRemainsPendingUntilWritten() async throws {
        _ = NSApplication.shared
        let terminal = AgentTerminal()
        try await terminal.start(
            executable: "/bin/sh", arguments: ["-c", "echo 'Pending output'; exec /bin/sleep 30"],
            environment: AgentCLI.environment(executable: "/bin/sh"), directory: "/")
        defer { terminal.stop() }
        var output: Data?
        try await waitUntil {
            output = await terminal.snapshotToSave()
            return output != nil
        }
        let snapshot = try #require(output)
        #expect(String(decoding: snapshot, as: UTF8.self) == "Pending output")
        #expect(await terminal.snapshotToSave() == snapshot)
        terminal.didSaveSnapshot(snapshot)
        #expect(await terminal.snapshotToSave() == nil)
    }

    @Test(arguments: [false, true])
    func controlCReturnsToAnInteractiveShellInTheSameWorktree(alternateScreen: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let cli = try fixture.commandCodeStub(
            #"""
            printf '%s' 4f371e83-3a27-4474-b85d-2fd93212a841 > "$MINDMAP_AGENT_SESSION_FILE"
            if [ "$4" = --session ]; then
                if /bin/ps -o state= -p "$(cat shell-job)" | /usr/bin/grep -q '^[[:space:]]*[^[:space:]Z]'; then
                    touch shell-job-overlap
                fi
                touch conversation-resumed
                exec /bin/sleep 30
            fi
            trap 'exit 0' INT
            printf 'Original terminal output\nMore terminal output\nFinal terminal output\n'
            if \#(alternateScreen ? "true" : "false"); then
                printf '\033[?1049hAlternate screen content\n'
            fi
            printf '\033[?2004h'
            touch agent-ready
            while IFS= read -r line; do :; done
            """#)
        let shell = try fixture.cliStub(
            "test-shell",
            #"""
            #!/bin/sh
            test "$1" = -i && test -t 0 || exit 40
            test -z "$MINDMAP_MCP_TOKEN$MINDMAP_MCP_SOCKET$MINDMAP_AGENT_SESSION_FILE" || exit 41
            PS1='Mindmap test shell$ ' ENV=/dev/null exec /bin/sh "$@"
            """#)
        var project = ProjectTopic()
        project.location = try await GitWorkspace().project(at: fixture.repository.path)
        let root = MapNode(content: .project(project))
        let topic = AgentTopic()
        let node = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(node, parent: root.id)).edit)
        let disk = LaunchTestDisk(directory: fixture.data, board: board)
        let workspace = WorkspaceStore(disk: disk, interactiveShell: shell.path)
        await workspace.loadIfNeeded()
        let address = NodeAddress(boardID: board.id, nodeID: node.id)
        let detectCLI: @MainActor (AgentCLIKind) async -> AgentCLI.Executable? = { _ in
            .init(path: cli.path, supportsSessionIntegration: true)
        }
        try await workspace.launchAgent(topic, at: address, detectCLI: detectCLI)
        let terminal = try #require(workspace.terminals[address])
        defer {
            terminal.stop()
            workspace.terminals[address]?.stop()
        }
        let run = try #require(workspace.agentRuns[address])
        let directory = URL(fileURLWithPath: run.directory)
        try await waitUntil {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("agent-ready").path)
        }
        #expect(terminal.view.sendKey(.c, modifiers: [.ctrl]))

        try await waitUntil { workspace.agentRuns[address]?.state == .exited && terminal.isShell }
        #expect(workspace.terminals[address] === terminal)
        #expect(workspace.agentRuns[address]?.exitCode == 0)
        #expect(workspace.mcpGrants.isEmpty)
        #expect(workspace.savedConversation(at: address) != nil)
        let saved = try #require(await workspace.agentFiles.snapshot(for: run.id))
        #expect(saved.hasPrefix("Original terminal output\nMore terminal output\nFinal terminal output"))
        #expect(!saved.contains("Alternate screen content"))
        #expect(!saved.contains("Mindmap test shell$"))
        try await waitUntil {
            guard let snapshot = await terminal.snapshotToSave() else { return false }
            let text = String(decoding: snapshot, as: UTF8.self)
            return text.hasPrefix("Original terminal output\nMore terminal output\nFinal terminal output")
                && text.hasSuffix("Mindmap test shell$")
        }
        #expect(terminal.view.paste(text: "pwd -P > shell-directory"))
        let returnKey = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: terminal.view.window?.windowNumber ?? 0, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
                keyCode: UInt16(kVK_Return)))
        terminal.view.keyDown(with: returnKey)
        let marker = directory.appendingPathComponent("shell-directory")
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        let actual = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path)

        #expect(
            terminal.view.paste(
                text:
                    #"/bin/sh -c 'trap "" HUP TERM; echo $$ > shell-job.tmp; mv shell-job.tmp shell-job; exec /bin/sleep 30' &"#
            ))
        terminal.view.keyDown(with: returnKey)
        let shellJobMarker = directory.appendingPathComponent("shell-job")
        try await waitUntil { FileManager.default.fileExists(atPath: shellJobMarker.path) }
        let background = try #require(
            pid_t(
                try String(contentsOf: shellJobMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let shellSession = getsid(background)
        defer {
            if shellSession > 0, getsid(background) == shellSession { _ = kill(background, SIGKILL) }
        }
        try await workspace.resumeAgent(at: address, detectCLI: detectCLI)
        #expect(workspace.terminals[address] !== terminal)
        try await waitUntil {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("conversation-resumed").path)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("shell-job-overlap").path))
        workspace.stopAgent(at: address)
        try await waitUntil { workspace.agentRuns[address]?.state == .stopped }
        #expect(workspace.terminals[address] == nil)

        try await workspace.openAgentShell(at: address, owner: UUID())
        #expect(workspace.terminals[address]?.isShell == true)
        try await workspace.interruptAllAgents()
        #expect(workspace.terminals[address] == nil)
        #expect(workspace.agentRuns[address]?.state == .stopped)
    }

    @Test func agentExitDoesNotOpenAShellInAReplacementDirectory() async throws {
        _ = NSApplication.shared
        let fixture = try ScratchRepository()
        defer { fixture.cleanUp() }
        let cli = try fixture.commandCodeStub(
            """
            trap 'exit 0' INT
            touch agent-ready
            while IFS= read -r line; do :; done
            """)
        let shell = try fixture.cliStub("test-shell", "#!/bin/sh\ntouch shell-started\nexec /bin/sleep 30\n")
        var project = ProjectTopic()
        project.location = try await GitWorkspace().project(at: fixture.repository.path)
        let root = MapNode(content: .project(project))
        let topic = AgentTopic()
        let node = MapNode(content: .agent(topic))
        var board = MindMapBoard(root: root)
        board.apply(try #require(board.inserting(node, parent: root.id)).edit)
        let disk = LaunchTestDisk(directory: fixture.data, board: board)
        let workspace = WorkspaceStore(disk: disk, interactiveShell: shell.path)
        await workspace.loadIfNeeded()
        let address = NodeAddress(boardID: board.id, nodeID: node.id)
        try await workspace.launchAgent(topic, at: address, detectCLI: { _ in .init(path: cli.path) })
        let terminal = try #require(workspace.terminals[address])
        defer { terminal.stop() }
        let run = try #require(workspace.agentRuns[address])
        let directory = URL(fileURLWithPath: run.directory)
        try await waitUntil {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("agent-ready").path)
        }
        let moved = fixture.home.appendingPathComponent("Moved worktree")
        try fixture.git(["worktree", "move", run.directory, moved.path])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        #expect(terminal.view.sendKey(.c, modifiers: [.ctrl]))
        try await waitUntil { workspace.agentRuns[address]?.state == .exited }
        #expect(workspace.terminals[address] == nil)
        #expect(workspace.agentRuns[address]?.exitCode == 0)
        #expect(workspace.agentRuns[address]?.error != nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("shell-started").path))
        await #expect(throws: WorkspaceIssue.self) {
            try await workspace.openAgentShell(at: address, owner: UUID())
        }
        #expect(workspace.terminals[address] == nil)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkspaceIssue("Timed out waiting for the test process.")
    }

    private func request(
        _ path: String, token: String, method: String, params: [String: Any] = [:]
    ) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ])
        let response = try await Task.detached {
            let descriptor = try MCPSocket.open()
            defer { Darwin.close(descriptor) }
            guard try MCPSocket.withAddress(path, { connect(descriptor, $0, $1) }) == 0 else {
                throw WorkspaceIssue("Could not connect to the test socket.")
            }
            let bytes = try JSONEncoder().encode(MCPEnvelope(token: token, message: body))
            MCPSocket.writeMessage(bytes, to: descriptor)
            return MCPSocket.readMessage(from: descriptor)
        }.value
        let received = try #require(response)
        return try #require(JSONSerialization.jsonObject(with: received) as? [String: Any])
    }

    private var mapCheckout: WorktreeLocation {
        WorktreeLocation(
            directory: "/checkout", gitCommonDirectory: "/project/.git", branch: "test", commit: "sha",
            isPrimary: false)
    }

    private func mapRun(on board: MindMapBoard, for agent: MapNode) -> AgentRun {
        var run = AgentRun(
            address: NodeAddress(boardID: board.id, nodeID: agent.id), worktree: mapCheckout,
            cli: .codex, executable: "/usr/bin/true")
        run.state = .running
        return run
    }

    private func holdGit(
        _ git: isolated GitWorkspace, perform: @Sendable (isolated GitWorkspace) -> Void
    ) {
        perform(git)
    }

    private func semaphoreWasSignaled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }

    private func workspaceMapCall(
        _ workspace: WorkspaceStore, token: String, name: String, arguments: [String: Any]
    ) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments],
        ])
        let bytes = try JSONEncoder().encode(MCPEnvelope(token: token, message: body))
        let received = try #require(await workspace.handleMCP(bytes))
        return try #require(JSONSerialization.jsonObject(with: received) as? [String: Any])
    }

    private func toolResult(_ response: [String: Any]) throws -> [String: Any] {
        let result = try #require(response["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: String]])
        let text = try #require(content.first?["text"])
        return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}

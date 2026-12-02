import Foundation
import Testing

@testable import MindMapCore

struct TopicOutlineTests {
    @Test func markdownHeadingsAndNestedListsBecomeOneReversibleEdit() throws {
        let initial = MindMapBoard()
        var board = initial
        let owner = board.roots[0].id
        let source = """
            # Launch
            ## Account access
            1. Sign in
               - Email link
               - Passkey
            2) Create account
            ## Rollout
            * Beta
              with the support team
            + General availability
            """
        let paste = try #require(try board.pastingTextOutline(source, under: owner))
        let undo = board.apply(paste.edit)
        #expect(try board.validated().nodes[owner]?.children == paste.ids)
        #expect(
            board.copiedBranches(Set(paste.ids))?.textOutline
                == "Launch\n\tAccount access\n\t\tSign in\n\t\t\tEmail link\n\t\t\tPasskey\n\t\tCreate account\n\tRollout\n\t\tBeta\n\t\twith the support team\n\t\tGeneral availability"
        )
        #expect(board.nodes.values.contains { $0.text == "Beta\nwith the support team" })
        let again = try #require(try board.pastingTextOutline(source, under: owner))
        #expect(Set(again.ids).isDisjoint(with: paste.ids))
        let redo = board.apply(undo)
        #expect(board == initial)
        board.apply(redo)
        #expect(board.nodes[owner]?.children == paste.ids)
    }

    @Test func tabAndSpaceOutlinesRoundTripWithOrderedRoots() throws {
        var board = MindMapBoard()
        let source = "\n    交付\r\n\t\t客户端\r\n            登录\r\n        验证\r\n    上线\r\n        监控\n"
        let expected = "交付\n\t客户端\n\t\t登录\n\t验证\n上线\n\t监控"
        let paste = try #require(
            try board.pastingTextOutline(
                source, under: nil,
                positionRoots: { forest in
                    #expect(forest.textOutline == expected)
                    return [forest.roots[0].id: CGPoint(x: 20, y: 80), forest.roots[1].id: CGPoint(x: 20, y: 360)]
                }))
        board.apply(paste.edit)
        #expect(board.roots.suffix(2).map(\.id) == paste.ids)
        #expect(board.roots.last?.position == CGPoint(x: 20, y: 360))
        let copied = try #require(board.copiedBranches(Set(paste.ids)))
        #expect(copied.textOutline == expected)
        let roundTrip = try #require(try board.pastingTextOutline(copied.textOutline, under: board.roots[0].id))
        board.apply(roundTrip.edit)
        #expect(try board.validated().copiedBranches(Set(roundTrip.ids))?.textOutline == expected)

        let titled = try #require(try board.pastingTextOutline("支持范围\n• 中文\n• English", under: board.roots[0].id))
        board.apply(titled.edit)
        #expect(board.copiedBranches(Set(titled.ids))?.textOutline == "支持范围\n\t中文\n\tEnglish")
    }

    @Test(arguments: [
        "", "hello", "  - one item  \r\n", "One line\nAnother line\n\nLast paragraph",
        "   Paragraph one\n   Paragraph two", "v1.2\r\n1.2 meters", "Heading\n    Child\n  Uneven dedent",
        "A paragraph\n- an example\nThe paragraph continues.", "```markdown\n# Sample\n- item\n```",
    ])
    func ambiguousTextIsLeftForNormalPaste(_ text: String) throws {
        let board = MindMapBoard()
        #expect(try board.pastingTextOutline(text, under: nil) == nil)
    }

    @Test func mixedOutlinesRetainTheirTextAndParentage() throws {
        var board = MindMapBoard()
        let root = board.roots[0].id
        let text = "Launch\n  Accounts\n    - Email link\n    - Passkey\n  Rollout\n    - Beta"
        let mixed = try #require(try board.pastingTextOutline(text, under: root))
        board.apply(mixed.edit)
        #expect(
            board.copiedBranches(Set(mixed.ids))?.textOutline
                == "Launch\n\tAccounts\n\t\tEmail link\n\t\tPasskey\n\tRollout\n\t\tBeta")
        let markdown = try #require(
            try board.pastingTextOutline("# Release\nInternal build.\n## Verify\n- Smoke test", under: root))
        board.apply(markdown.edit)
        #expect(board.nodes[markdown.ids[0]]?.text == "Release\nInternal build.")
        #expect(board.nodes[markdown.ids[0]]?.children.compactMap { board.nodes[$0]?.text } == ["Verify"])
    }

    @Test func oversizedOutlineIsRejectedBeforeCreatingAnyTopics() throws {
        let board = MindMapBoard()
        let text = String(repeating: "- Item\n", count: MindMapBoard.maximumNodeCount)
        #expect(throws: BranchPasteError.topicLimit) { try board.pastingTextOutline(text, under: board.roots[0].id) }
    }
}

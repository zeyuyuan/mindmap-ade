import BlockDocuments
import Foundation
import Testing

@Test func markdownPreservesBlocksSoftBreaksAndInlineStyles() throws {
    let markdown =
        "# 发布计划\n- [ ] **复查** [清单](https://example.com/check)\n- [x] Ship\n> 验收  \n第二行\n````swift\nlet fence = \"```\"\n````\n"
    let value = BlockDocument(markdown: markdown)
    #expect(value.blocks.map(\.kind) == [.heading1, .task, .completedTask, .quote, .code, .paragraph])
    #expect(value.blocks[1].runs.first == .init("复查", marks: .bold))
    #expect(value.blocks[1].runs.last?.link == "https://example.com/check")
    #expect(value.blocks[3].text == "验收\n第二行")
    #expect(value.blocks[4].language == "swift")
    #expect(BlockDocument(markdown: value.markdown) == value)
    #expect(try JSONDecoder().decode(BlockDocument.self, from: JSONEncoder().encode(value)) == value)
}

@Test func existingPlainTextRemainsLiteralWhenExchangedAsMarkdown() {
    let original = "# literal\n- not a list\n**asterisks** and [brackets]\n\n"
    let document = BlockDocument(plainText: original)
    #expect(document.blocks.allSatisfy { $0.kind == .paragraph })
    #expect(BlockDocument(markdown: document.markdown) == document)
}

@Test func emphasisAndLinksCanSpanASoftBreak() {
    let doc = BlockDocument(blocks: [
        .init(.bullet, runs: [.init("one\ntwo", marks: .bold, link: "https://example.com")])
    ])
    #expect(BlockDocument(markdown: doc.markdown) == doc)
}

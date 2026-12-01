import Foundation

extension BlockDocument.Block.Kind {
    public init?(shortcut: String) {
        switch shortcut {
        case "#": self = .heading1
        case "##": self = .heading2
        case "###": self = .heading3
        case "-", "*", "+": self = .bullet
        case "[]", "[ ]", "- [ ]": self = .task
        case "[x]", "[X]", "- [x]", "- [X]": self = .completedTask
        case ">": self = .quote
        case "```": self = .code
        default: return nil
        }
    }

    fileprivate var markdownPrefix: String {
        switch self {
        case .paragraph, .code: ""
        case .heading1: "# "
        case .heading2: "## "
        case .heading3: "### "
        case .bullet: "- "
        case .task: "- [ ] "
        case .completedTask: "- [x] "
        case .quote: "> "
        }
    }
}

extension BlockDocument {
    public init(markdown: String) {
        let lines = Self.lines(markdown)
        var blocks: [Block] = []
        var index = 0
        while index < lines.count {
            var line = lines[index]
            index += 1
            let fence = line.prefix(while: { $0 == "`" })
            if fence.count >= 3, !line.dropFirst(fence.count).contains("`") {
                let language = line.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                while index < lines.count {
                    let next = lines[index]
                    index += 1
                    let trimmed = next.trimmingCharacters(in: .whitespaces)
                    if trimmed.count >= fence.count && trimmed.allSatisfy({ $0 == "`" }) { break }
                    code.append(next)
                }
                blocks.append(
                    Block(.code, runs: [Run(code.joined(separator: "\n"))], language: language.isEmpty ? nil : language)
                )
                continue
            }
            var kind = Block.Kind.paragraph
            for prefix in ["- [ ]", "- [x]", "- [X]", "###", "##", "#", "-", "*", "+", ">"]
            where line.hasPrefix(prefix + " ") {
                kind = Block.Kind(shortcut: prefix) ?? .paragraph
                line.removeFirst(prefix.count + 1)
                break
            }
            // Markdown's two-space hard break keeps visual lines in the same editable block.
            var body = ""
            while line.hasSuffix("  "), index < lines.count {
                body += line.dropLast(2) + "\n"
                line = lines[index]
                index += 1
            }
            blocks.append(Block(kind, runs: Self.inlineRuns(body + line)))
        }
        self.init(blocks: blocks)
    }

    public static func inlineRuns(_ text: String) -> [Run] {
        parseInline(text, includingLinkLabels: true)
    }

    private static func parseInline(_ text: String, includingLinkLabels: Bool) -> [Run] {
        guard !text.isEmpty else { return [] }
        var options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        options.appliesSourcePositionAttributes = includingLinkLabels && text.contains("[")
        guard text.contains(where: { "*_`[\\".contains($0) }),
            let parsed = try? AttributedString(markdown: text, options: options)
        else { return [Run(text)] }
        return parsed.runs.flatMap { span -> [Run] in
            let intent = span.inlinePresentationIntent ?? []
            var marks: Marks = []
            if intent.contains(.stronglyEmphasized) { marks.insert(.bold) }
            if intent.contains(.emphasized) { marks.insert(.italic) }
            if intent.contains(.code) { marks.insert(.code) }
            let visible = String(parsed.characters[span.range])
            let link = span.link?.absoluteString
            // Foundation attaches the URL to the entire label, flattening emphasis inside it.
            if includingLinkLabels, let link, let source = span.markdownSourcePosition,
                let range = Range(source, in: text), text[range] != visible
            {
                let label = parseInline(String(text[range]), includingLinkLabels: false)
                if label.map(\.text).joined() == visible {
                    return label.map { Run($0.text, marks: $0.marks.union(marks), link: link) }
                }
            }
            return [Run(visible, marks: marks, link: link)]
        }
    }

    public var markdown: String {
        blocks.map { block in
            if block.kind == .code {
                let body = block.text
                let fence = Self.fence(in: body, minimum: 3)
                return fence + (block.language ?? "") + "\n" + body + "\n" + fence
            }
            let body = Self.inlineMarkdown(block.runs)
            if block.kind == .paragraph,
                ["# ", "## ", "### ", "- ", "+ ", "> "].contains(where: body.hasPrefix)
            {
                return "\\" + body
            }
            return block.kind.markdownPrefix + body
        }.joined(separator: "\n")
    }

    private static func fence(in text: String, minimum: Int) -> String {
        var longest = 0
        var count = 0
        for value in text.utf8 {
            count = value == 96 ? count + 1 : 0
            longest = max(longest, count)
        }
        return String(repeating: "`", count: max(minimum, longest + 1))
    }

    private static func inlineMarkdown(_ runs: [Run]) -> String {
        var result = ""
        var open: [String] = []
        var link: String?
        func close(to count: Int) {
            while open.count > count { result += open.removeLast() }
        }
        func finishLink() {
            if let link {
                let destination = link.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(
                    of: ")", with: "%29")
                result += "](" + destination + ")"
            }
        }
        for run in runs {
            if run.link != link {
                close(to: 0)
                finishLink()
                link = run.link
                if link != nil { result += "[" }
            }
            var marks: [String] = []
            if run.marks.contains(.bold) { marks.append("**") }
            if run.marks.contains(.italic) { marks.append("_") }
            let common = zip(open, marks).prefix(while: { $0 == $1 }).count
            close(to: common)
            for next in marks.dropFirst(common) {
                result += next
                open.append(next)
            }
            if run.marks.contains(.code) {
                let delimiter = fence(in: run.text, minimum: 1)
                let pad = run.text.hasPrefix("`") || run.text.hasSuffix("`") ? " " : ""
                result += delimiter + pad + run.text + pad + delimiter
            } else {
                for char in run.text {
                    if char == "\n" {
                        result += "  \n"
                        continue
                    }
                    if "\\*`_[]".contains(char) { result += "\\" }
                    result.append(char)
                }
            }
        }
        close(to: 0)
        finishLink()
        return result
    }
}

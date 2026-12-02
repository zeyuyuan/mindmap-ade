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
        let hasCodeTags = text.range(of: "<code>", options: .literal) != nil && text.contains("</code>")
        guard hasCodeTags || text.contains(where: { "*_`[\\&".contains($0) }),
            let parsed = try? AttributedString(markdown: text, options: options)
        else { return [Run(text)] }
        var inCodeTag = false
        return parsed.runs.flatMap { span -> [Run] in
            let intent = span.inlinePresentationIntent ?? []
            let visible = String(String.UnicodeScalarView(parsed.unicodeScalars[span.range]))
            if hasCodeTags, intent.contains(.inlineHTML) {
                if visible == "<code>" {
                    inCodeTag = true
                    return []
                }
                if visible == "</code>", inCodeTag {
                    inCodeTag = false
                    return []
                }
            }
            var marks: Marks = []
            if intent.contains(.stronglyEmphasized) { marks.insert(.bold) }
            if intent.contains(.emphasized) { marks.insert(.italic) }
            if intent.contains(.code) || inCodeTag { marks.insert(.code) }
            let link = span.link?.absoluteString
            // Foundation attaches the URL to the entire label, flattening emphasis inside it.
            if includingLinkLabels, let link, let source = span.markdownSourcePosition,
                let range = Range(source, in: text)
            {
                // Foundation excludes code fences at either end of a link label from its source range.
                let start =
                    text[..<range.lowerBound].lastIndex(where: { $0 != "`" }).map { text.index(after: $0) }
                    ?? text.startIndex
                let end = text[range.upperBound...].firstIndex(where: { $0 != "`" }) ?? text.endIndex
                let label = text[start..<end]
                let codeLabel = hasCodeTags && label.range(of: "<code>", options: .literal) != nil
                if label != visible || codeLabel {
                    let runs = parseInline(String(label), includingLinkLabels: false)
                    if runs.map(\.text).joined() == visible || codeLabel {
                        return runs.map { Run($0.text, marks: $0.marks.union(marks), link: link) }
                    }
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
        let readable = writeInline(runs, protectingBoundaries: false)
        guard runs.contains(where: { !$0.marks.isEmpty }),
            runs.count > 1 || runs[0].text.first?.isWhitespace == true || runs[0].text.last?.isWhitespace == true
        else { return readable }
        // CommonMark's delimiter rules depend on both neighbors. Native selections can start or end anywhere.
        let inline = readable.replacingOccurrences(of: "  \n", with: "\n")
        if Block(runs: inlineRuns(inline)).runs == runs { return readable }
        return writeInline(runs, protectingBoundaries: true)
    }

    private static func writeInline(_ runs: [Run], protectingBoundaries: Bool) -> String {
        var result = ""
        var open: [String] = []
        var link: String?
        func close(to count: Int) {
            while open.count > count { result += open.removeLast() }
        }
        func finishLink() {
            if let link {
                let destination = link.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "(", with: "\\(").replacingOccurrences(of: ")", with: "\\)")
                result += "](" + destination + ")"
            }
        }
        for (index, run) in runs.enumerated() {
            if run.link != link {
                close(to: 0)
                finishLink()
                link = run.link
                if link != nil { result += "[" }
            }
            var marks: [String] = []
            if run.marks.contains(.bold) { marks.append("**") }
            if run.marks.contains(.italic) { marks.append(protectingBoundaries ? "_" : "*") }
            let common = zip(open, marks).prefix(while: { $0 == $1 }).count
            close(to: common)
            for next in marks.dropFirst(common) {
                result += next
                open.append(next)
            }
            if run.marks.contains(.code) {
                result += inlineCode(run.text)
            } else {
                appendText(
                    run.text, protectingBoundaries: protectingBoundaries, endsBlock: index == runs.count - 1,
                    to: &result)
            }
        }
        close(to: 0)
        finishLink()
        return result
    }
    private static func inlineCode(_ text: String) -> String {
        if text.contains("\n") {
            // CommonMark code spans replace newlines with spaces. Inline HTML keeps a native soft break.
            var result = "<code>"
            for scalar in text.unicodeScalars {
                if scalar.properties.isWhitespace || scalar.properties.isPatternSyntax {
                    result += "&#\(scalar.value);"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
            return result + "</code>"
        }
        let delimiter = fence(in: text, minimum: 1)
        let trimmedByMarkdown = text.hasPrefix(" ") && text.hasSuffix(" ") && text.contains(where: { $0 != " " })
        let pad = text.hasPrefix("`") || text.hasSuffix("`") || trimmedByMarkdown ? " " : ""
        return delimiter + pad + text + pad + delimiter
    }

    private static func appendText(_ text: String, protectingBoundaries: Bool, endsBlock: Bool, to output: inout String)
    {
        let scalars = text.unicodeScalars
        let hasWebAddress = text.range(of: "www.", options: .caseInsensitive) != nil
        for position in scalars.indices {
            let scalar = scalars[position]
            let last = scalars.index(after: position) == scalars.endIndex
            if (protectingBoundaries && (position == scalars.startIndex || last))
                || (last && endsBlock && text.hasSuffix("  "))
            {
                // Character references preserve whitespace and punctuation inside emphasis delimiters.
                output += "&#\(scalar.value);"
            } else if scalar == "\n" {
                output += "  \n"
            } else {
                if "\\*`_[]&<".unicodeScalars.contains(scalar)
                    || (scalar == ":" && scalars[position...].starts(with: "://".unicodeScalars))
                    || (scalar == "." && hasWebAddress)
                {
                    output += "\\"
                }
                output.unicodeScalars.append(scalar)
            }
        }
    }

}

import Foundation

/// Paragraph boundaries belong to the document. A newline inside a run is a soft break.
public struct BlockDocument: Codable, Equatable, Sendable {
    public struct Marks: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let bold = Self(rawValue: 1)
        public static let italic = Self(rawValue: 2)
        public static let code = Self(rawValue: 4)
    }

    public struct Run: Codable, Equatable, Sendable {
        public var text: String
        public var marks: Marks
        public var link: String?

        public init(_ text: String, marks: Marks = [], link: String? = nil) {
            self.text = text
            self.marks = marks
            self.link = link
        }
    }

    public struct Block: Codable, Equatable, Sendable {
        public enum Kind: String, CaseIterable, Codable, Sendable {
            case paragraph, heading1, heading2, heading3, bullet, task, completedTask, quote, code
        }

        public var kind: Kind
        public var runs: [Run]
        public var language: String?

        public init(_ kind: Kind = .paragraph, runs: [Run] = [], language: String? = nil) {
            self.kind = kind
            self.runs = []
            self.language = language
            for run in runs { append(run) }
        }

        public var text: String { runs.map(\.text).joined() }

        public mutating func append(_ run: Run) {
            guard !run.text.isEmpty else { return }
            if let last = runs.last, last.marks == run.marks, last.link == run.link {
                runs[runs.count - 1].text.append(run.text)
            } else {
                runs.append(run)
            }
        }
    }

    public let blocks: [Block]

    public init(blocks: [Block]) {
        self.blocks = blocks.isEmpty ? [Block()] : blocks
    }

    public init(plainText: String) {
        self.init(blocks: Self.lines(plainText).map { Block(runs: [Run($0)]) })
    }

    public var plainText: String { blocks.map(\.text).joined(separator: "\n") }

    static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }
}

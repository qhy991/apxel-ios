import Foundation

/// Foundation parses the Markdown. SwiftUI needs the block structure separately
/// because Text only renders inline presentation intents.
public struct ReplyMarkdown: Sendable {
    public enum Content: Sendable {
        case prose(AttributedString, heading: Int?)
        case code(String, language: String?)
        case divider
        case table([[AttributedString]], [PresentationIntent.TableColumn.Alignment])
    }

    public struct Block: Sendable {
        public let content: Content
        public let marker: String?
        public let depth: Int
        public let quoted: Bool
    }

    public let blocks: [Block]

    public var plainText: String {
        blocks.map { block in
            switch block.content {
            case .prose(let text, _): String(text.characters)
            case .divider: ""
            case .code(let code, _): code
            case .table(let rows, _):
                rows.map { row in row.map { String($0.characters) }.joined(separator: "  ") }.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    public init(_ source: String) {
        var result: [Block] = []
        var previousItem: Int?
        var tableID: Int?
        var rows: [[AttributedString]] = []
        var alignment: [PresentationIntent.TableColumn.Alignment] = []

        func finishTable() {
            if !rows.isEmpty {
                result.append(Block(content: .table(rows, alignment), marker: nil, depth: 0, quoted: false))
            }
            rows = []
            tableID = nil
        }

        guard let parsed = try? AttributedString(markdown: source, options: .init(failurePolicy: .returnPartiallyParsedIfPossible)) else {
            blocks = [Block(content: .prose(AttributedString(source), heading: nil), marker: nil, depth: 0, quoted: false)]
            return
        }
        for (intent, range) in parsed.runs[\.presentationIntent] {
            var text = AttributedString(parsed[range])
            // Output can include untrusted mail. Never follow a generated URL or load remote media.
            text.link = nil
            text.imageURL = nil
            text.presentationIntent = nil
            for run in text.runs.reversed() where run.inlinePresentationIntent?.contains(.softBreak) == true {
                text.replaceSubrange(run.range, with: AttributedString("\n"))
            }
            var heading: Int?
            var marker: String?
            var depth = 0
            var quoted = false
            var item: Int?
            var column = 0
            var row = 0
            var table = false
            var content: Content?
            for component in intent?.components ?? [] {
                switch component.kind {
                case .header(let level): heading = level
                case .blockQuote: quoted = true
                case .thematicBreak: content = .divider
                case .codeBlock(let language):
                    var code = String(text.characters)
                    if code.last == "\n" { code.removeLast() }
                    content = .code(code, language: language)
                case .listItem(let number):
                    depth += 1
                    if item == nil {
                        item = component.identity
                        marker = "\(number)."
                    }
                case .unorderedList where depth == 1: marker = "•"
                case .tableCell(let index): column = index
                case .tableRow(let index): row = index
                case .table(let columns):
                    if tableID != component.identity {
                        finishTable()
                        tableID = component.identity
                        alignment = columns.map(\.alignment)
                    }
                    table = true
                default: break
                }
            }
            if table {
                // The parser omits empty cells. Use the source coordinates to keep columns aligned.
                while rows.count <= row { rows.append([]) }
                if rows[row].isEmpty { rows[row] = Array(repeating: AttributedString(), count: alignment.count) }
                if rows[row].indices.contains(column) { rows[row][column] = text }
                continue
            }
            finishTable()
            if item == previousItem { marker = nil }
            previousItem = item
            result.append(Block(content: content ?? .prose(text, heading: heading), marker: marker,
                                depth: depth, quoted: quoted))
        }
        finishTable()
        if result.isEmpty && !source.isEmpty {
            result.append(Block(content: .prose(AttributedString(source), heading: nil), marker: nil, depth: 0, quoted: false))
        }
        blocks = result
    }
}

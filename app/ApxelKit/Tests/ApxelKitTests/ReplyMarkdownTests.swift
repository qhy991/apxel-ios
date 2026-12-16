import Foundation
import Testing
@testable import ApxelKit

@Suite("Markdown replies")
struct ReplyMarkdownTests {
    @Test func headingsAndInlineFormatting() throws {
        let reply = ReplyMarkdown("# 标题\n\n**实付** 18.50 元\n第二行含 `a_b`")
        #expect(reply.plainText == "标题\n实付 18.50 元\n第二行含 a_b")
        guard case .prose(_, 1) = reply.blocks.first?.content,
              case .prose(let text, nil) = reply.blocks.last?.content else {
            Issue.record("Expected a heading and a paragraph")
            return
        }
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }

    @Test func listsQuotesAndDividers() {
        let reply = ReplyMarkdown("1. 第一项\n   - 嵌套\n2. 第二项\n\n> 注意\n\n---")
        #expect(reply.blocks.map(\.marker) == ["1.", "•", "2.", nil, nil])
        #expect(reply.blocks.map(\.depth) == [1, 2, 1, 0, 0])
        #expect(reply.blocks.filter(\.quoted).count == 1)
        guard case .divider = reply.blocks.last?.content else {
            Issue.record("Missing divider")
            return
        }
    }

    @Test func streamingCode() {
        for suffix in ["", "\n```"] {
            let reply = ReplyMarkdown("```swift\n    let x = \"**raw**\"" + suffix)
            guard case .code(let code, "swift") = reply.blocks.first?.content else {
                Issue.record("Missing code block")
                return
            }
            #expect(code == "    let x = \"**raw**\"")
        }
    }

    @Test func tableWithEmptyCell() {
        let reply = ReplyMarkdown("|商家|金额|\n|:--|--:|\n||12.90|\n\n正文")
        guard case .table(let rows, let alignment) = reply.blocks.first?.content else {
            Issue.record("Missing table")
            return
        }
        #expect(rows.map { $0.map { String($0.characters) } } == [["商家","金额"],["","12.90"]])
        #expect(alignment.last == .right)
        #expect(reply.blocks.count == 2)
    }

    @Test func generatedURLsStayInert() {
        let reply = ReplyMarkdown("[查看](https://example.org) ![图片](https://example.org/image)")
        guard case .prose(let text, _) = reply.blocks.first?.content else {
            Issue.record("Missing labels")
            return
        }
        #expect(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        #expect(reply.plainText == "查看 图片")
    }
}

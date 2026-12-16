import ApxelKit
import SwiftUI

/// Shared by the chat, assistant, inbox analysis and Omni. The source stays unchanged for sharing.
struct MarkdownReply: View, Equatable {
    private let source: String

    init(_ source: String) { self.source = source }

    var body: some View {
        let blocks = ReplyMarkdown(source).blocks
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { index in
                let block = blocks[index]
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if block.depth > 0 {
                        Text(verbatim: block.marker ?? "")
                            .monospacedDigit().fontWeight(.medium).foregroundStyle(Color.apxel)
                            .frame(minWidth: 16, alignment: .trailing)
                            .accessibilityHidden(block.marker == nil)
                    }
                    content(block.content)
                }
                .padding(.leading, CGFloat(min(4, max(0, block.depth - 1))) * 16)
                .padding(.leading, block.quoted ? 13 : 0)
                .overlay(alignment: .leading) {
                    if block.quoted { Capsule().fill(Color.apxel.opacity(0.55)).frame(width: 3) }
                }
                .foregroundStyle(Color.primary.opacity(block.quoted ? 0.78 : 1))
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func content(_ block: ReplyMarkdown.Content) -> some View {
        switch block {
        case .prose(let text, let level):
            inline(text)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : level == nil ? .body : .headline)
                .lineSpacing(4)
                .accessibilityAddTraits(level == nil ? [] : .isHeader)
        case .divider:
            Divider().padding(.vertical, 3)
        case .code(let code, let language):
            ReplyCode(code: code, language: language)
        case .table(let rows, let alignment):
            ScrollView(.horizontal) {
                Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(rows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(rows[row].indices, id: \.self) { column in
                                let align = alignment[column]
                                inline(rows[row][column])
                                    .font(row == 0 ? .subheadline.bold() : .subheadline)
                                    .monospacedDigit()
                                    .frame(minWidth: 64, maxWidth: 230, alignment: align == .right ? .trailing : align == .center ? .center : .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 12).padding(.vertical, 10)
                                    .gridColumnAlignment(align == .right ? .trailing : align == .center ? .center : .leading)
                            }
                        }
                        .background(row == 0 ? Color.apxel.opacity(0.12) : Color.secondary.opacity(row.isMultiple(of: 2) ? 0.08 : 0.03))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func inline(_ text: AttributedString) -> Text {
        var styled = text
        for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
            styled[run.range].font = .system(.callout, design: .monospaced)
            styled[run.range].backgroundColor = Color.secondary.opacity(0.12)
        }
        return Text(styled)
    }
}

private struct ReplyCode: View {
    let code: String
    let language: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                if let language { Text(verbatim: language).lineLimit(1) }
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                } label: {
                    if copied { Label("Copied", systemImage: "checkmark") }
                    else { Label("Copy", systemImage: "doc.on.doc") }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.apxel)
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(1.5)); copied = false } catch {}
                }
                .onChange(of: code) { copied = false }
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(minHeight: 40)
            Divider()
            ScrollView(.horizontal) {
                Text(verbatim: code).font(.system(.footnote, design: .monospaced))
                    .lineSpacing(3).fixedSize().padding(12)
            }
        }
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }
}

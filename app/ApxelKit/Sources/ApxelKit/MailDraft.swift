import Foundation

/// Only a literal address in the addressee position can populate a recipient.
/// Neither generated text nor an address quoted later in the body is used for delivery.
public struct MailDraft: Sendable, Equatable {
    public let recipient: String
    public let subject: String
    public let body: String
    public let instructions: String

    public init(request: String) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if let draft = Self.addressed(text) {
            self = draft
        } else {
            recipient = ""
            subject = ""
            body = ""
            instructions = text
        }
    }

    private init(address: String, subject: String, body: String, instructions: String) {
        recipient = address
        self.subject = subject
        self.body = body
        self.instructions = instructions
    }

    /// Only offer an unambiguous From address, after an explicit tap. Do not
    /// extract recipients from the subject, preview, reply instructions or model.
    public static func reply(to message: InboxMessage) -> Self {
        let from = message.sender.trimmingCharacters(in: .whitespaces)
        let candidate = from.wholeMatch(of: /[^<>@]*<([^<>]+)>/).map { String($0.1) } ?? from
        let address = addressed("Email " + candidate)?.recipient
        let subject = message.subject
        let title = subject.isEmpty || subject.lowercased().hasPrefix("re:") ? subject : "Re: " + subject
        return Self(address: address == candidate ? candidate : "", subject: title, body: "", instructions: "")
    }

    static func addressed(_ request: String) -> Self? {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 16384, text.filter({ $0 == "@" }).count == 1,
              !text.contains(where: { $0.isNewline }) else { return nil }
        let prefix = /^(?:请\s*)?(?:帮我\s*)?(?:给|向|发(?:送)?(?:一?封)?(?:电子)?邮件给|写(?:一?封)?(?:电子)?邮件给|(?:send\s+(?:an?\s+)?)?e-?mail\s+(?:to\s+)?)\s*/.ignoresCase()
        guard let intro = text.prefixMatch(of: prefix) else { return nil }
        let afterIntro = text[intro.range.upperBound...]
        let mailbox = /^[a-zA-Z0-9_+-]+(?:\.[a-zA-Z0-9_+-]+)*@(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}/
        guard let match = afterIntro.prefixMatch(of: mailbox) else { return nil }
        let address = String(match.output)
        let remainder = afterIntro[match.range.upperBound...]
        guard address.utf8.count <= 254, address.prefix(while: { $0 != "@" }).count <= 64,
              remainder.first.map({ $0.isWhitespace || "，,：:。；;！!、".contains($0) || !$0.isASCII }) ?? true
        else { return nil }
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "，,：:；;"))
        func strip(_ source: String, _ pattern: Regex<Substring>) -> String? {
            guard let marker = source.prefixMatch(of: pattern) else { return nil }
            return source[marker.range.upperBound...].trimmingCharacters(in: separators)
        }
        var tail = String(remainder).trimmingCharacters(in: separators)
        if !intro.output.contains("邮件"), intro.output.contains("给") || intro.output.contains("向") {
            guard let rest = strip(tail, /^(?:发(?:送)?|写|寄)(?:一?封)?(?:电子)?邮件/) else { return nil }
            tail = rest
        }
        var title = ""
        if let label = tail.prefixMatch(of: /^(?:主题(?:是|为)?|subject)\s*[:：]?\s*([^，,;；]+)[，,;；]/.ignoresCase()) {
            title = String(label.1).trimmingCharacters(in: .whitespaces)
            tail = tail[label.range.upperBound...].trimmingCharacters(in: separators)
        }
        let statement = /^(?:告诉(?:他们|她们|他|她|它|对方)?|跟(?:他|她|它|对方)说|正文(?:是|为)?|内容(?:是|为)?|就说|说|saying\b|tell (?:him|her|them)\b|body\b)/.ignoresCase()
        let message = strip(tail, statement) ?? (tail.hasPrefix("请帮我") ? "" : tail)
        if title.isEmpty {
            let firstLine = message.prefix { !"。！？.!?".contains($0) }
            title = String(firstLine.prefix(32)) + (firstLine.count > 32 ? "…" : "")
        }
        return Self(address: address, subject: title, body: message, instructions: message.isEmpty ? tail : message)
    }
}

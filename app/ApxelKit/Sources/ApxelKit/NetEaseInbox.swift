import Foundation
import Network

public enum InboxError: Error, Equatable {
    case invalidAccount, authorization, access, connection, mailboxState, malformed, tooLarge, changed, keychain
}

/// The only supported host is the personal 163 service. No account data in errors or logs.
public struct NetEaseAccount: Sendable {
    public let address: String
    let code: String

    public init(address: String, code: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.wholeMatch(of: /[a-z0-9_+.-]{1,64}@163\.com/) != nil,
              code.wholeMatch(of: /[A-Za-z0-9]{8,64}/) != nil else { throw InboxError.invalidAccount }
        self.address = address
        self.code = code
    }

    public func inbox() async throws -> [InboxMessage] {
        try await connect { try await $0.list() }
    }

    public func preview(_ message: InboxMessage) async throws -> MailPreview {
        try await connect { try await $0.preview(message) }
    }

    /// Read only the filtered snapshot. All previews share one TLS connection
    /// and the same mailbox generation. A missing UID invalidates the batch.
    public func taskPreviews(_ messages: [InboxMessage]) async throws -> [String: MailPreview] {
        guard !messages.isEmpty else { return [:] }
        return try await connect { try await $0.taskPreviews(messages) }
    }

    private func connect<T: Sendable>(_ operation: @Sendable (IMAPSession) async throws -> T) async throws -> T {
        let pipe = NetEaseConnection()
        let timeout = DispatchWorkItem { pipe.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 35, execute: timeout)
        defer { timeout.cancel(); pipe.cancel() }
        return try await withTaskCancellationHandler {
            let session = IMAPSession(transport: pipe, account: self)
            return try await operation(session)
        } onCancel: { pipe.cancel() }
    }
}

public struct InboxMessage: Identifiable, Sendable, Equatable {
    public let uid: UInt32
    let validity: UInt32
    public let sender: String
    public let subject: String
    public let date: Date?
    public let unread: Bool
    public var id: String { "\(validity):\(uid)" }
}

protocol IMAPTransport: Sendable {
    func read() async throws -> Data
    func write(_ bytes: Data) async throws
}

private final class NetEaseConnection: IMAPTransport {
    private let connection = NWConnection(host: "imap.163.com", port: 993, using: .tls)

    init() { connection.start(queue: .global(qos: .utility)) }
    func cancel() { connection.cancel() }

    func read() async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, _, _ in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: InboxError.connection) }
            }
        }
    }

    func write(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if error != nil { continuation.resume(throwing: InboxError.connection) }
                else { continuation.resume() }
            })
        }
    }
}

/// A one-shot IMAP reader. Consume literal bytes by length so message text cannot become protocol.
actor IMAPSession {
    private let transport: any IMAPTransport
    private let account: NetEaseAccount
    private var buffer = Data()
    private var received = 0
    private var number = 0
    private static let previewLimit = 98304

    init(transport: any IMAPTransport, account: NetEaseAccount) {
        self.transport = transport
        self.account = account
    }

    private func fill() async throws {
        let bytes = try await transport.read()
        guard !bytes.isEmpty else { throw InboxError.connection }
        received += bytes.count
        guard received <= 1024 * 1024 else { throw InboxError.tooLarge }
        buffer.append(bytes)
    }

    private func line() async throws -> String {
        while true {
            if let end = buffer.range(of: Data([13, 10])) {
                let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                buffer.removeSubrange(..<end.upperBound)
                return line
            }
            guard buffer.count <= 65536 else { throw InboxError.tooLarge }
            try await fill()
        }
    }

    private struct Response {
        let line: String
        let data: Data?
        var uid: UInt32? {
            line.firstMatch(of: /\bUID +(\d+)\b/.ignoresCase()).flatMap { UInt32($0.1) }
        }
    }

    private func command(_ request: String, denied: InboxError = .access) async throws -> [Response] {
        number += 1
        let tag = "A\(number)"
        try await transport.write(Data("\(tag) \(request)\r\n".utf8))
        var result: [Response] = []
        while result.count < 512 {
            var row = try await line()
            if row.hasPrefix(tag + " ") {
                let status = row.split(separator: " ").dropFirst().first?.uppercased()
                guard status == "OK" else { throw denied }
                return result
            }
            guard row.hasPrefix("* "), !row.uppercased().hasPrefix("* BYE") else { throw InboxError.connection }
            var bytes: Data?
            if let literal = row.firstMatch(of: /\{(\d+)\}$/) {
                guard let count = Int(literal.1), count <= Self.previewLimit else { throw InboxError.tooLarge }
                while buffer.count < count { try await fill() }
                bytes = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                row += try await line()
                guard row.hasSuffix(")") else { throw InboxError.malformed }
            }
            result.append(Response(line: row, data: bytes))
        }
        throw InboxError.tooLarge
    }

    private func open() async throws -> (count: Int?, validity: UInt32) {
        guard try await line().uppercased().hasPrefix("* OK") else { throw InboxError.connection }
        _ = try await command("LOGIN \"\(account.address)\" \"\(account.code)\"", denied: .authorization)
        _ = try await command(#"ID ("name" "Apxel" "version" "1.0" "vendor" "Apxel" "os" "iOS")"#)
        let records = try await command("EXAMINE INBOX")
        var count: Int?
        var validity: UInt32?
        for record in records {
            let value = record.line.uppercased()
            if let match = value.firstMatch(of: /^\* +(\d+) +EXISTS/) { count = Int(match.1) }
            if let match = value.firstMatch(of: /\[UIDVALIDITY +(\d+)\]/) { validity = UInt32(match.1) }
        }
        guard let validity, validity > 0 else { throw InboxError.mailboxState }
        return (count, validity)
    }

    // Coremail can acknowledge EXAMINE with UIDVALIDITY but no EXISTS.
    // Never infer an empty inbox or use sequence numbers from a different mailbox generation.
    private func statusCount(validity: UInt32) async throws -> Int {
        let records = try await command("STATUS INBOX (MESSAGES UIDVALIDITY)", denied: .mailboxState)
        for record in records {
            let value = record.line.uppercased()
            guard let match = value.wholeMatch(of: /\* +STATUS +(?:"INBOX"|INBOX) +\(([^()]*)\) */),
                  let messages = match.1.firstMatch(of: /\bMESSAGES +(\d+)\b/),
                  let count = UInt32(messages.1),
                  let version = match.1.firstMatch(of: /\bUIDVALIDITY +(\d+)\b/),
                  let current = UInt32(version.1) else { continue }
            guard current == validity else { throw InboxError.changed }
            return Int(count)
        }
        throw InboxError.mailboxState
    }

    func list() async throws -> [InboxMessage] {
        let (exists, validity) = try await open()
        let count: Int
        if let exists { count = exists }
        else { count = try await statusCount(validity: validity) }
        guard count > 0 else { return [] }
        let records = try await command("FETCH \(max(1, count - 19)):\(count) (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
        var messages: [UInt32: InboxMessage] = [:]
        for record in records {
            guard let bytes = record.data, let uid = record.uid else { continue }
            let fields = MailContent.headers(bytes)
            messages[uid] = InboxMessage(uid: uid, validity: validity, sender: fields["from"] ?? "",
                subject: fields["subject"] ?? "", date: MailContent.date(fields["date"]),
                unread: !record.line.lowercased().contains("\\seen"))
        }
        guard !messages.isEmpty else { throw InboxError.changed }
        return messages.values.sorted { $0.uid > $1.uid }
    }

    func taskPreviews(_ messages: [InboxMessage]) async throws -> [String: MailPreview] {
        guard (1...20).contains(messages.count), Set(messages.map(\.uid)).count == messages.count,
              messages.allSatisfy({ $0.uid > 0 }) else { throw InboxError.malformed }
        let (_, validity) = try await open()
        guard messages.allSatisfy({ $0.validity == validity }) else { throw InboxError.changed }
        let ids = messages.map { String($0.uid) }.joined(separator: ",")
        // 20 × 32 KiB leaves room for protocol framing in the 1 MiB session.
        let records = try await command("UID FETCH \(ids) (UID RFC822.SIZE BODY.PEEK[]<0.32768>)")
        var previews: [String: MailPreview] = [:]
        for message in messages {
            try Task.checkCancellation()
            previews[message.id] = try Self.parsePreview(records, uid: message.uid)
        }
        return previews
    }

    func preview(_ message: InboxMessage) async throws -> MailPreview {
        let (_, validity) = try await open()
        guard validity == message.validity else { throw InboxError.changed }
        let records = try await command("UID FETCH \(message.uid) (UID RFC822.SIZE BODY.PEEK[]<0.\(Self.previewLimit)>)")
        return try Self.parsePreview(records, uid: message.uid)
    }

    private static func parsePreview(_ records: [Response], uid: UInt32) throws -> MailPreview {
        guard let item = records.first(where: { $0.uid == uid && $0.data != nil }),
              let bytes = item.data else { throw InboxError.changed }
        let size = item.line.firstMatch(of: /RFC822\.SIZE +(\d+)/.ignoresCase()).flatMap { Int($0.1) }
        return MailContent.preview(bytes, partial: (size ?? Int.max) > bytes.count)
    }
}

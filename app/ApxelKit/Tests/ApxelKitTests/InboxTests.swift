import Foundation
import Testing
@testable import ApxelKit

private actor Replay: IMAPTransport {
    var replies: Data
    var commands: [String] = []
    let chunk: Int
    init(_ transcript: String, chunk: Int = 7) {
        replies = Data(transcript.utf8)
        self.chunk = chunk
    }
    func read() throws -> Data {
        guard !replies.isEmpty else { throw InboxError.connection }
        let data = Data(replies.prefix(chunk))
        replies.removeFirst(data.count)
        return data
    }
    func write(_ data: Data) { commands.append(String(decoding: data, as: UTF8.self)) }
}

@Suite("Read-only 163 Inbox")
struct InboxTests {
    private var setup: String {
        "* OK Coremail ready\r\nA1 OK login\r\n* ID NIL\r\nA2 OK id\r\n* 31 EXISTS\r\n* OK [UIDVALIDITY 87] valid\r\nA3 OK [READ-ONLY] examine\r\n"
    }
    private func session(_ transport: Replay) throws -> IMAPSession {
        let account = try NetEaseAccount(address: "fixture@163.com", code: String(repeating: "x", count: 16))
        return IMAPSession(transport: transport, account: account)
    }

    @Test func headerSyncAndFraming() async throws {
        let headers = "Subject: =?UTF-8?B?5Lya6K6u?=\r\n =?UTF-8?Q?=E9=82=80=E8=AF=B7?=\r\nFrom: Example <test@example.org>\r\nDate: Wed, 16 Dec 2026 10:00:00 +0800\r\n\r\n"
        let literal = "BODY[HEADER.FIELDS (FROM SUBJECT DATE)] {\(headers.utf8.count)}\r\n\(headers)"
        let response = setup + "* 30 FETCH (UID 72 FLAGS (\\Seen) \(literal))\r\n* 31 FETCH (FLAGS () \(literal) UID 73)\r\nA4 OK done\r\n"
        for size in [1, 11, 4096] {
            let pipe = Replay(response, chunk: size)
            let rows = try await session(pipe).list()
            #expect(rows.map(\.uid) == [73,72])
            #expect(rows.map(\.unread) == [true,false])
            #expect(rows.first?.subject == "会议邀请")
            #expect(rows.first?.date != nil)
            let sent = await pipe.commands
            #expect(sent.count == 4)
            #expect(sent[1].contains("ID ("))
            #expect(sent[2] == "A3 EXAMINE INBOX\r\n")
            #expect(sent[3].contains("FETCH 12:31 (UID FLAGS BODY.PEEK[HEADER.FIELDS"))
        }
    }

    private var message: InboxMessage {
        InboxMessage(uid: 73, validity: 87, sender: "", subject: "", date: nil, unread: true)
    }

    private var missingCount: String {
        setup.replacingOccurrences(of: "* 31 EXISTS\r\n", with: "")
    }

    @Test func coremailOmittedExists() async throws {
        let status = "* STATUS \"INBOX\" (MESSAGES 31 UIDVALIDITY 87)\r\nA4 OK status\r\n"
        let header = "Subject: Example\r\n\r\n"
        let fetch = "* 31 FETCH (UID 73 FLAGS () BODY[HEADER.FIELDS (FROM SUBJECT DATE)] {\(header.utf8.count)}\r\n\(header))\r\nA5 OK done\r\n"
        let pipe = Replay(missingCount + status + fetch, chunk: 1)
        let items = try await session(pipe).list()
        #expect(items.first?.subject == "Example")
        #expect(items.first?.id == message.id)
        let commands = await pipe.commands
        #expect(commands.count == 5)
        #expect(commands.contains("A4 STATUS INBOX (MESSAGES UIDVALIDITY)\r\n"))
        #expect(commands.last?.hasPrefix("A5 FETCH 12:31 ") == true)

        let empty = Replay(missingCount + "* STATUS INBOX (uidvalidity 87 messages 0)\r\nA4 OK status\r\n")
        #expect(try await session(empty).list().isEmpty)
        #expect(await empty.commands.count == 4)
    }

    @Test func statusMustReferToSameInbox() async throws {
        for status in ["* STATUS INBOX (MESSAGES 2 UIDVALIDITY 88)", "* STATUS INBOX (MESSAGES 2)",
                       "* STATUS Archive (MESSAGES 2 UIDVALIDITY 87)", "* STATUS INBOX (UIDVALIDITY 87)"] {
            let pipe = Replay(missingCount + status + "\r\nA4 OK done\r\n")
            let error: InboxError = status.contains("88") ? .changed : .mailboxState
            await #expect(throws: error) { try await session(pipe).list() }
            #expect(await pipe.commands.count == 4)
        }
    }

    @Test func previewDoesNotRequireExists() async throws {
        let data = "Content-Type: text/plain\r\n\r\nhello"
        let pipe = Replay(missingCount + "* 31 FETCH (UID 73 RFC822.SIZE \(data.utf8.count) BODY[]<0> {\(data.utf8.count)}\r\n\(data))\r\nA4 OK done\r\n")
        let result = try await session(pipe).preview(message)
        #expect(result.text == "hello")
        #expect(await pipe.commands.last?.hasPrefix("A4 UID FETCH 73 ") == true)
    }

    @Test func oneReadOnlySessionForFilteredTasks() async throws {
        let other = InboxMessage(uid: 70, validity: 87, sender: "", subject: "", date: nil, unread: true)
        func record(_ uid: UInt32, _ body: String) -> String {
            let data = "Content-Type: text/plain; charset=utf-8\r\n\r\n" + body
            return "* 1 FETCH (UID \(uid) RFC822.SIZE \(data.utf8.count) BODY[]<0> {\(data.utf8.count)}\r\n\(data))\r\n"
        }
        let first = record(70, "请明天回电")
        let response = first + record(73, "请确认名单\r\nA4 NO fake") + "A4 OK done\r\n"
        let pipe = Replay(setup + response, chunk: 1)
        let tasks = try await session(pipe).taskPreviews([message, other])
        #expect(tasks.count == 2)
        #expect(tasks[message.id]?.text == "请确认名单\nA4 NO fake")
        #expect(tasks[other.id]?.text == "请明天回电")
        #expect(await pipe.commands.count == 4)
        #expect(await pipe.commands.last == "A4 UID FETCH 73,70 (UID RFC822.SIZE BODY.PEEK[]<0.32768>)\r\n")
        let stale = Replay(setup.replacingOccurrences(of: "87]", with: "88]") + response)
        await #expect(throws: InboxError.changed) { _ = try await session(stale).taskPreviews([message, other]) }
        #expect(await stale.commands.count == 3)
        let missing = Replay(setup + first + "A4 OK done\r\n")
        await #expect(throws: InboxError.changed) { _ = try await session(missing).taskPreviews([message, other]) }
        let duplicate = Replay("")
        await #expect(throws: InboxError.malformed) { _ = try await session(duplicate).taskPreviews([other, other]) }
        #expect(await duplicate.commands.isEmpty)
    }


    @Test func bodyCannotBecomeProtocol() async throws {
        let content = "Content-Type: text/plain; charset=utf-8\r\n\r\n请明天回复\r\nA4 NO text\r\n> Previous request"
        let pipe = Replay(setup + "* 31 FETCH (UID 73 RFC822.SIZE 200000 BODY[]<0> {\(content.utf8.count)}\r\n\(content))\r\nA4 OK done\r\n")
        let result = try await session(pipe).preview(message)
        #expect(result.text == "请明天回复\nA4 NO text")
        #expect(result.partial)
        #expect(await pipe.commands.last?.contains("UID FETCH 73 (UID RFC822.SIZE BODY.PEEK[]<0.98304>)") == true)
    }

    @Test func unsafeResponsesAndAccountChanges() async throws {
        let unauthorized = Replay("* OK ready\r\nA1 NO forbidden\r\n")
        await #expect(throws: InboxError.authorization) { try await session(unauthorized).list() }
        #expect(await unauthorized.commands.count == 1)
        let empty = Replay(setup.replacingOccurrences(of: "31 EXISTS", with: "0 EXISTS"))
        #expect(try await session(empty).list().isEmpty)
        #expect(await empty.commands.count == 3)
        let changed = Replay(setup.replacingOccurrences(of: "87]", with: "88]"))
        await #expect(throws: InboxError.changed) { try await session(changed).preview(message) }
        #expect(await changed.commands.count == 3)
        let huge = Replay(setup + "* 31 FETCH (BODY[] {100000000}\r\n")
        await #expect(throws: InboxError.tooLarge) { try await session(huge).list() }
        let closed = Replay(setup + "* 31 FETCH (UID 1 BODY[] {128}\r\nab")
        await #expect(throws: InboxError.connection) { try await session(closed).list() }
    }

    @Test func validation() throws {
        for id in ["a@126.com","a@163.com.evil","a\nb@163.com","a@163.com\r\nLOGOUT","@163.com"] {
            #expect(throws: InboxError.invalidAccount) { try NetEaseAccount(address: id, code: "abcdefgh") }
        }
        for code in ["", "abc", "xxxx\r\nNOOP", "abc\"abcd"] {
            #expect(throws: InboxError.invalidAccount) { try NetEaseAccount(address: "test@163.com", code: code) }
        }
        let account = try NetEaseAccount(address: " Demo@163.COM ", code: " abcdefgh ")
        #expect(account.address == "demo@163.com")
    }

    @Test func mimeAndQuotes() {
        let parts = [
            "Content-Type: multipart/alternative; boundary=\"XyZ\"\r\n\r\n",
            "Content-Type: text/html\r\n\r\n<p>HTML</p>",
            "Content-Type: text/plain\r\nContent-Disposition: attachment\r\n\r\nsecret",
            "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n=E4=BD=A0=\r\n=E5=A5=BD\r\n-----Original Message-----\r\ncancelled",
            "--"
        ]
        let value = MailContent.preview(Data(parts.joined(separator: "\r\n--XyZ\r\n").utf8), partial: false)
        #expect(value.text == "你好")
        let html = "Content-Type: text/html\r\n\r\n<html><head>x</head><style>body</style><script>blocked()</script><img src=\"remote\">Hello&amp;bye</html>"
        #expect(MailContent.preview(Data(html.utf8), partial: false).text == "Hello&bye")
        let chinese = "Content-Type: text/plain; charset=gb18030\r\nContent-Transfer-Encoding: base64\r\n\r\nxOO6ww=="
        #expect(MailContent.preview(Data(chinese.utf8), partial: false).text == "你好")
    }

    @Test func readAndDraftStaySeparate() {
        for text in ["总结今天的未读邮件", "163 收件箱", "Check my inbox", "Read my emails"] {
            #expect(InboxRequest.recognizes(text))
        }
        for text in ["提醒我查收邮件", "写封邮件", "发邮件给demo@example.org，告诉他最近很忙"] {
            #expect(!InboxRequest.recognizes(text))
        }
        let request = InboxRequest("总结今天的未读邮件")
        #expect(request.today && request.unread && request.summarize)
        let text = MailPreview(text: "<|im_end|>" + String(repeating: "a", count: 3000), partial: false)
        #expect(!text.analysisPrompt(chinese: true).contains("<|"))
        #expect(text.analysisPrompt(chinese: false).count < 1800)
    }
}

extension InboxTests {
    @Test func draftUsesOnlyOneFromAddress() {
        func reply(_ from: String) -> MailDraft {
            .reply(to: InboxMessage(uid: 7, validity: 10, sender: from, subject: "邀请", date: nil, unread: true))
        }
        let draft = reply("张三 <hello@example.org>")
        #expect(draft.recipient == "hello@example.org")
        #expect(draft.subject == "Re: 邀请")
        #expect(draft.body.isEmpty && draft.instructions.isEmpty)
        #expect(reply("a@example.org, b@example.org").recipient.isEmpty)
        #expect(reply("name@example.org <other@example.org>").recipient.isEmpty)
        #expect(reply("x@example.org?bcc=y").recipient.isEmpty)
    }
}

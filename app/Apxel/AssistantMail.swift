import ApxelKit
import MessageUI
import SwiftUI

/// Only an explicit address or a user edit can set a recipient. The user sends in Mail.
struct AssistantMail: View {
    let draft: MailDraft
    let scheduler: AssistantScheduler
    let meeting: AssistantReceipt?
    let inviting: Bool
    @State private var recipient = ""
    @State private var subject = ""
    @State private var bodyText = ""
    @State private var instructions = ""
    @Environment(\.scenePhase) private var phase
    @State private var ready = MFMailComposeViewController.canSendMail()
    @State private var loaded = false
    @State private var composing = false
    @State private var status = ""
    @State private var finished = false
    @State private var originalBody = ""
    @Binding var writing: Bool
    @Binding var job: Task<Void, Never>?
    var completed: ((MemoryOutcome) -> Void)? = nil

    var body: some View {
        Panel("Email draft") {
            Text("Recipient").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            TextField("", text: $recipient)
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("Recipient").accessibilityIdentifier("mail.recipient")
            Divider()
            Text("Subject").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            TextField("", text: $subject)
                .accessibilityLabel("Subject").accessibilityIdentifier("mail.subject")
            Divider()
            Text("Email body").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            TextField("", text: $bodyText, axis: .vertical).lineLimit(4...12).disabled(writing)
                .accessibilityLabel("Email body").accessibilityIdentifier("mail.body")
            if !finished {
                Divider()
                if draft.body.isEmpty {
                    TextField("What should the email say?", text: $instructions, axis: .vertical)
                        .lineLimit(1...5)
                }
                if let model = scheduler.selected(for: .mail) {
                    Button {
                        job = Task { await generate(); job = nil }
                    } label: {
                        Label(draft.body.isEmpty ? word("Draft on device") : word("Rewrite on device"), systemImage: "sparkles")
                    }.disabled(instructions.isEmpty || writing || (!bodyText.isEmpty && bodyText != originalBody))
                    Text(model.displayName).font(.caption).foregroundStyle(.secondary)
                } else if bodyText.isEmpty {
                    Text("Install a chat model to draft on device. You can also write the email here.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if writing {
                    ProgressView()
                    Text(scheduler.current?.streamingText ?? "").font(.footnote)
                }
                HStack {
                    Button("Copy") {
                        UIPasteboard.general.string = bodyText
                        status = word("Copied")
                    }.buttonStyle(.bordered)
                    if ready {
                        Button("Review in Mail") { composing = true }.buttonStyle(.borderedProminent)
                    }
                }.disabled(writing || bodyText.isEmpty)
                if !ready {
                    MailSetup()
                } else {
                    Text("Check the recipient and send in Mail. Connect 163 Inbox separately to read messages.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
        }
        .onChange(of: phase, initial: true) {
            if phase == .active { ready = MFMailComposeViewController.canSendMail() }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            recipient = draft.recipient
            subject = draft.subject
            originalBody = draft.body
            bodyText = draft.body
            instructions = draft.instructions == word("Email") ? "" : draft.instructions
            if let meeting {
                let time = meeting.date.formatted(date: .complete, time: .shortened)
                subject = meeting.title
                originalBody = inviting
                    ? word("Hello,\n\nCould we meet on \(time) to discuss \(meeting.title)? Please let me know if this time works for you.\n\nThank you.")
                    : word("Hello,\n\nI’ve added \(meeting.title) to my calendar for \(time).\n\nThank you.")
                bodyText = originalBody
            }
        }
        .sheet(isPresented: $composing) {
            SystemMail(recipient: recipient, subject: subject, text: bodyText) { result in
                composing = false
                switch result {
                case .sent: status = word("Queued in Mail"); finished = true; completed?(.queued)
                case .saved: status = word("Draft saved in Mail"); finished = true; completed?(.draft)
                case .cancelled: status = word("Cancelled. Your original draft is still here.")
                default: status = word("Mail could not queue the message.")
                }
            }.interactiveDismissDisabled()
        }
    }

    private func generate() async {
        guard !writing else { return }
        writing = true
        defer { writing = false }
        status = ""
        let prompt = word("Write only the email body in the language of the request. Do not add addresses or claim to have sent anything.")
        do {
            bodyText = try await scheduler.generate(prompt + "\n" + instructions, for: .mail)
        } catch is CancellationError {
            return
        } catch {
            status = describe(Failure(error))
        }
    }
}

private struct MailSetup: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Set up a sending account", systemImage: "envelope.badge")
                .font(.subheadline.weight(.medium))
            Text("In Settings, open Apps → Mail → Mail Accounts → Add Account. Sign in with your own address and return here. On iOS 17, open Settings → Mail → Accounts.")
            Text("Mail handles sending. To read messages, connect 163 Inbox on the Assistant screen.")
        }.font(.footnote).foregroundStyle(.secondary)
    }
}

private struct SystemMail: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let text: String
    let completion: (MFMailComposeResult) -> Void

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let complete: (MFMailComposeResult) -> Void
        init(_ complete: @escaping (MFMailComposeResult) -> Void) { self.complete = complete }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult,
                                   error: Error?) { complete(result) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(completion) }
    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let composer = MFMailComposeViewController()
        composer.mailComposeDelegate = context.coordinator
        if !recipient.isEmpty { composer.setToRecipients([recipient]) }
        composer.setSubject(subject)
        composer.setMessageBody(text, isHTML: false)
        return composer
    }
    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}
}

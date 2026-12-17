import ApxelKit
import ContactsUI
import SwiftUI

extension SystemRequest.Action {
    var title: String {
        switch self {
        case .contact: word("Contacts")
        case .shortcut: word("Shortcuts")
        default: word("Maps & directions")
        }
    }
}

struct SystemActionCard: View {
    let request: SystemRequest
    let compose: (String) -> Void
    @Environment(\.openURL) private var openURL
    @State private var mode: SystemRequest.Action
    @State private var name: String
    @State private var origin: String
    @State private var picking = false
    @State private var person: CNContact?
    @State private var confirm = false
    @State private var failed = false

    init(request: SystemRequest, compose: @escaping (String) -> Void) {
        self.request = request
        self.compose = compose
        _mode = State(initialValue: request.action)
        _name = State(initialValue: request.target)
        _origin = State(initialValue: request.origin)
    }

    private var link: URL? { SystemRequest.link(mode, target: name, origin: origin) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if mode == .contact {
                contacts
            } else if mode == .shortcut {
                Label("Shortcuts", systemImage: "square.stack.3d.up.fill").font(.headline)
                TextField("Exact shortcut name", text: $name)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Check the name first. Shortcuts may perform actions as soon as they open. No input is attached.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { confirm = true } label: {
                    Label("Review shortcut", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.disabled(link == nil)
                    .confirmationDialog(Text("Run “\(name)” in Shortcuts?"), isPresented: $confirm, titleVisibility: .visible) {
                        Button("Run shortcut", role: .destructive) { open() }
                        Button("Cancel", role: .cancel) {}
                    }
            } else {
                maps
            }
            if failed {
                Text("Couldn’t open the app. Check that it’s installed and try again.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderedProminent).tint(Color.apxel)
        .textFieldStyle(.roundedBorder)
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private var maps: some View {
        Label("Maps & directions", systemImage: "map.fill").font(.headline)
        Picker("Travel mode", selection: $mode) {
            Text("Search").tag(SystemRequest.Action.search)
            Text("Drive").tag(SystemRequest.Action.drive)
            Text("Walk").tag(SystemRequest.Action.walk)
            Text("Transit").tag(SystemRequest.Action.transit)
        }.pickerStyle(.segmented)
        if mode != .search {
            TextField("Start · current location in Maps", text: $origin)
        }
        TextField(mode == .search ? word("Place or category") : word("Destination"), text: $name)
        Text("Only the places and travel mode go to Apple Maps when you tap below. Maps handles location.")
            .font(.footnote).foregroundStyle(.secondary)
        Button(action: open) {
            Label("Open in Apple Maps", systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity)
        }.disabled(link == nil)
    }

    private func open() {
        guard let link else { return }
        openURL(link) { accepted in failed = !accepted }
    }

    @ViewBuilder private var contacts: some View {
        Label("Contacts", systemImage: "person.crop.circle").font(.headline)
        if !name.isEmpty { Text(verbatim: name).font(.title3.bold()).textSelection(.enabled) }
        Text("Search in the system picker. Only the contact you select is shared with Apxel.")
            .font(.footnote).foregroundStyle(.secondary)
        Button { picking = true } label: {
            Label("Choose a contact", systemImage: "person.crop.circle.badge.plus").frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $picking) {
            ContactPicker { selection in
                picking = false
                if let selection { person = selection }
            }.ignoresSafeArea()
        }
        if let person {
            Divider()
            Text(verbatim: CNContactFormatter.string(from: person, style: .fullName) ?? person.organizationName)
                .font(.headline)
            if person.phoneNumbers.isEmpty && person.emailAddresses.isEmpty {
                Text("No phone number or email address.").foregroundStyle(.secondary)
            }
            ForEach(person.phoneNumbers, id: \.identifier) { item in
                let number = item.value.stringValue
                HStack {
                    Text(verbatim: number).textSelection(.enabled)
                    Spacer()
                    if let url = SystemRequest.phoneLink(number) {
                        Button("Call") { openURL(url) { accepted in failed = !accepted } }
                    }
                }
            }
            ForEach(person.emailAddresses, id: \.identifier) { item in
                let address = item.value as String
                HStack {
                    Text(verbatim: address).textSelection(.enabled)
                    Spacer()
                    if MailDraft(request: "Email " + address).recipient == address && !address.isEmpty {
                        Button("Draft email") { compose(address) }
                    }
                }
            }
        }
    }
}

private struct ContactPicker: UIViewControllerRepresentable {
    let finish: (CNContact?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
        return picker
    }

    func updateUIViewController(_ picker: CNContactPickerViewController, context: Context) {}

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let finish: (CNContact?) -> Void
        init(_ finish: @escaping (CNContact?) -> Void) { self.finish = finish }
        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { finish(nil) }
        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) { finish(contact) }
    }
}

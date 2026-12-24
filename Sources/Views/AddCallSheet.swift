import SwiftUI

/// Contact list with search, or a typed number. Used by "Add Call" and "New Message".
struct PeoplePicker: View {
    @ObservedObject var bridge: BluetoothBridgeService
    let title: String
    let verb: String
    let icon: String
    /// White page for New Message, black for Add Call inside the call window.
    let surface: ArcSurface
    /// Returns why it could not be done, or nil when it worked (the caller closes the sheet).
    let choose: (String) -> String?
    let cancel: () -> Void
    @State private var query = ""
    @State private var problem: String?

    var body: some View {
        let people = bridge.searchContacts(query).filter { !$0.dialableNumber.isEmpty }
        let typed = PhoneEntry.typedNumber(query)
        NavigationStack {
            List {
                if let typed {
                    Button { pick(typed) } label: {
                        Label("\(verb) \(typed)", systemImage: icon).font(.headline).foregroundStyle(surface.green)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }.listRowBackground(Color.clear)
                }
                ForEach(people, id: \.dialableNumber) { entry in
                    Button { pick(entry.dialableNumber) } label: {
                        HStack(spacing: 12) {
                            ContactMonogram(name: entry.name, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name).font(.headline).foregroundStyle(surface.text)
                                Text(entry.number).font(.subheadline).foregroundStyle(surface.secondary)
                            }
                            Spacer()
                            Image(systemName: icon).foregroundStyle(surface.green)
                        }.contentShape(Rectangle())
                    }.listRowBackground(Color.clear)
                }
            }
            .buttonStyle(.plain)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(GlassBackground(surface: surface))
            .safeAreaInset(edge: .top, spacing: 0) {
                SearchPill(text: $query, prompt: "Name or number").padding(.horizontal, 16).padding(.vertical, 8)
            }
            .overlay {
                if people.isEmpty && typed == nil {
                    EmptyNote(title: query.isEmpty ? "No contacts" : "No match",
                              text: query.isEmpty ? "Type a number above, or allow contacts in the Contacts tab." : "Type the full number to use it.",
                              icon: "person.crop.circle", surface: surface)
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
            .problemAlert($problem, bridge: bridge)
        }
        .tint(surface.text)
        .preferredColorScheme(surface.scheme)
    }

    private func pick(_ number: String) { problem = choose(number) }
}

/// "Add Call": tapping someone dials them on the SIM phone.
struct AddCallSheet: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        PeoplePicker(bridge: bridge, title: "Add Call", verb: "Call", icon: "phone.fill", surface: .call, choose: { number in
            let problem = bridge.placeCall(number)
            if problem == nil { dismiss() }
            return problem
        }, cancel: { dismiss() })
    }
}

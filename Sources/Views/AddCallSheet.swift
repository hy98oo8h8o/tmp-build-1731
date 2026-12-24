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
        VStack(spacing: 0) {
            HStack {
                IconButton(icon: "xmark", label: "Cancel", surface: surface, action: cancel).padding(.leading, -12)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title)).font(.arc(.largeTitle, .semibold)).foregroundStyle(surface.text).lineLimit(1).minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                SearchField(text: $query, prompt: "Name or number", surface: surface)
            }.frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let typed {
                        Button { pick(typed) } label: {
                            Label(L(verb, ltr(PhoneNumbers.pretty(typed))), systemImage: icon).font(.arc(.headline, .semibold)).foregroundStyle(surface.green)
                                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(RowStyle())
                    }
                    ForEach(people, id: \.dialableNumber) { entry in
                        Button { pick(entry.dialableNumber) } label: {
                            HStack(spacing: 14) {
                                PersonTile(name: entry.name, number: entry.number, size: 42)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.name).font(.arc(.headline, .medium)).foregroundStyle(surface.text).lineLimit(1)
                                    Text(ltr(PhoneNumbers.pretty(entry.number))).font(.arc(.subheadline)).foregroundStyle(surface.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }.padding(.vertical, 10).contentShape(Rectangle())
                        }.buttonStyle(RowStyle()).accessibilityElement(children: .combine)
                        Rectangle().fill(surface.hairline).frame(height: 0.7).padding(.leading, 56)
                    }
                    if people.isEmpty && typed == nil {
                        EmptyNote(title: L(query.isEmpty ? "No contacts yet" : "Nothing found"),
                                  text: L(query.isEmpty ? "Type a number above, or allow contacts in the Contacts tab." : "Type the full number to use it."), surface: surface)
                    }
                }.padding(.bottom, 20)
            }.scrollDismissesKeyboard(.immediately)
        }
        .padding(.horizontal, 22).padding(.top, 8)
        .background(ArcBackground(surface: surface))
        .problemAlert($problem, bridge: bridge)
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
        PeoplePicker(bridge: bridge, title: "Add Call", verb: "Call %@", icon: "phone.fill", surface: .glass, choose: { number in
            let problem = bridge.placeCall(number)
            if problem == nil, ServiceNumber.emergencyOne(number) == nil { dismiss() }        // the emergency question stands on this sheet
            return problem
        }, cancel: { dismiss() })
    }
}

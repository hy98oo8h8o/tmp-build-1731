import SwiftUI

struct SpeedKey: Identifiable { let key: Character; var id: String { String(key) } }

/// Who belongs to a key.
struct SpeedPicker: View {
    let bridge: BluetoothBridgeService
    let item: SpeedKey
    let close: () -> Void
    var body: some View {
        PeoplePicker(bridge: bridge, title: L("Hold %@ to call", item.id), verb: "Choose %@", icon: "phone", surface: .page, choose: { number in
            ArcExtras.shared.setSpeed(item.key, number)
            Haptic.success()
            close()
            return nil
        }, cancel: close).arcSurroundings()
    }
}

struct SpeedDialPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var extras = ArcExtras.shared
    @State private var choosing: SpeedKey?

    var body: some View {
        Form {
            Section(footer: Text(L("Hold a key on the empty keypad to call that person.")).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)) {
                ForEach(Array("23456789"), id: \.self) { key in
                    let number = extras.speed[String(key)]
                    Button { choosing = SpeedKey(key: key) } label: {
                        HStack(spacing: 16) {
                            Text(String(key)).font(.arcFixed(25, .regular)).foregroundStyle(ArcRingPalette.textOnGlass)
                                .frame(width: 46, height: 46).background(ArcRingPalette.glass, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            if let number {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(bridge.displayName(number) ?? L("Speed dial")).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                                    Text(ltr(PhoneNumbers.pretty(number))).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                                }
                            } else {
                                Text(L("Choose a person")).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(RowStyle())
                    .swipeActions { if number != nil { Button { extras.setSpeed(key, nil) } label: { Label(L("Remove"), systemImage: "xmark") }.tint(ArcRingPalette.redFill) } }
                }
            }.listRowBackground(Color.clear)
            Section { NavigationLink(L("Emergency numbers")) { EmergencyPage(bridge: bridge) } }.listRowBackground(Color.clear)
        }
        .arcForm("Speed dial")
        .sheet(item: $choosing) { item in SpeedPicker(bridge: bridge, item: item) { choosing = nil } }
    }
}

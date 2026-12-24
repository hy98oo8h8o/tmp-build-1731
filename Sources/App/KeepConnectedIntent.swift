import AppIntents

/// Shortcuts action "Keep ArcRing connected". iOS starts ArcRing in the background for it, no screen opens.
/// `AudioPlaybackIntent` (iOS 17) tells iOS that this action starts audio, which is what keeps ArcRing running afterwards.
struct KeepConnectedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Keep ArcRing connected"
    static let description: IntentDescription? = IntentDescription("Starts ArcRing in the background and connects it to the SIM phone, without opening it.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await BluetoothBridgeService.shared.wakeFromShortcut()
        return .result()
    }
}

struct ArcRingShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: KeepConnectedIntent(),
            phrases: ["Keep \(.applicationName) connected", "Connect \(.applicationName)"],
            shortTitle: "Keep connected",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
    }
}

import SwiftUI

/// Settings > Call diagnostics: what the call sound is doing, in plain words, once a second.
/// Open it during a call with the chevron on the call screen. Shows no names or numbers.
struct CallDiagnosticsView: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let stats = CallAudioLink.shared.stats          // locked copy, safe to read from here
            Form {
                Section {
                    Text(summary(stats)).font(.headline).foregroundStyle(ArcRingPalette.textOnPage)
                    row("Voice link", stats.running ? CallAudioLink.shared.statusText : "No call right now")
                }
                Section(header: FormHeader(stats.running ? "Right now" : "Last call")) {
                    row("Caller's voice, packets in", "\(stats.packetsIn) per second")
                    row("Your voice, packets out", "\(stats.packetsOut) per second (50 is right)")
                    row("Answers from the SIM phone", "\(stats.answers) per second")
                    row("Delay", "\(stats.delayMs) ms (aims for \(stats.reserveMs) ms)")
                    row("Microphone level", level(stats.micLevel))
                    row("Caller's level", level(stats.callerLevel))
                    row("Sound goes through", route(stats.route))
                }
                Section(header: FormHeader("This call so far")) {
                    row("Moments without sound", "\(stats.gaps)")
                    row("Packets lost", "\(stats.lost)")
                    row("Catch-ups", "\(stats.catchUps)")
                    row("Gaps filled in", String(format: "%.1f %%", stats.hiddenPercent))
                    row("Audio restarts", "\(stats.audioRestarts)")
                    row("Last error", stats.lastError ?? "None")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(GlassBackground())
        .navigationTitle("Call diagnostics").navigationBarTitleDisplayMode(.inline)
    }

    private func summary(_ stats: CallAudioStats) -> String {
        guard stats.running else { return "Open this page during a call to see how the sound is doing." }
        if !stats.connected { return "The SIM phone is not answering on the voice link." }
        if stats.packetsIn == 0, stats.packetsOut == 0 { return "No voice is moving in either direction." }
        if stats.packetsIn == 0 { return "The SIM phone is not sending the caller's voice." }
        if stats.packetsOut < 40 { return "Your voice is not being sent steadily." }
        return "Voice is moving in both directions."
    }

    /// Peak 0...1 of the last second, as a percentage with a word for it.
    private func level(_ peak: Float) -> String {
        guard peak.isFinite else { return "Unknown" }
        let word = peak < 0.002 ? "Silent" : peak < 0.05 ? "Quiet" : peak < 0.9 ? "Good" : "Very loud"
        return "\(word), \(Int((min(1, max(0, peak)) * 100).rounded())) %"
    }

    /// "MicrophoneBuiltIn -> Receiver" in words.
    private func route(_ text: String) -> String {
        guard !text.isEmpty else { return "Unknown" }
        let names = ["MicrophoneBuiltIn": "iPhone microphone", "Receiver": "earpiece", "Speaker": "speaker", "BluetoothHFP": "Bluetooth",
                     "BluetoothA2DPOutput": "Bluetooth (sound only)", "BluetoothLE": "Bluetooth", "Headphones": "headphones",
                     "MicrophoneWired": "headset microphone", "CarAudio": "car", "USBAudio": "USB audio"]
        let sides = text.components(separatedBy: " -> ").map { side in
            side.split(separator: "+").map { names[String($0)] ?? String($0) }.joined(separator: " + ")
        }
        return sides.map { $0.isEmpty ? "none" : $0 }.joined(separator: " to ")
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).foregroundStyle(ArcRingPalette.secondaryOnPage).multilineTextAlignment(.trailing) }
            .foregroundStyle(ArcRingPalette.textOnPage)
    }
}

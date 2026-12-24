import SwiftUI

/// Settings > Call diagnostics: what the call sound is doing, in plain words, once a second.
/// Open it during a call with the chevron on the call screen. Shows no names or numbers.
struct CallDiagnosticsView: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let stats = CallAudioLink.shared.stats          // locked copy, safe to read from here
            Form { Group {
                Section {
                    Text(L(summary(stats))).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                    row("Voice link", stats.running ? L(CallAudioLink.shared.statusText) : L("No call right now"))
                }
                Section(header: FormHeader(stats.running ? "Right now" : "Last call")) {
                    row("Caller's voice, packets in", L("%@ per second", String(stats.packetsIn)))
                    row("Your voice, packets out", L("%@ per second (50 is right)", String(stats.packetsOut)))
                    row("Answers from the SIM phone", L("%@ per second", String(stats.answers)))
                    row("Delay", L("%@ ms (aims for %@ ms)", String(stats.delayMs), String(stats.reserveMs)))
                    row("Microphone level", level(stats.micLevel))
                    row("Caller's level", level(stats.callerLevel))
                    row("Sound goes through", route(stats.route))
                }
                Section(header: FormHeader(stats.running ? "This call so far" : "The whole last call")) {
                    row("Longest pause in your voice", L("%@ ms (20 is right)", String(stats.longestPauseMs)))
                    row("Moments without sound", "\(stats.gaps)")
                    row("Packets lost", "\(stats.lost)")
                    row("Catch-ups", "\(stats.catchUps)")
                    row("Gaps filled in", String(format: "%.1f %%", stats.hiddenPercent))
                    row("Audio restarts", "\(stats.audioRestarts)")
                    row("Last error", stats.lastError ?? L("None"))
                }
            }.listRowBackground(Color.clear) }
        }
        .arcForm("Call diagnostics")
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
        guard peak.isFinite else { return L("Unknown") }
        let word = peak < 0.002 ? "Silent" : peak < 0.05 ? "Quiet" : peak < 0.9 ? "Good" : "Very loud"
        return "\(L(word)), \(Int((min(1, max(0, peak)) * 100).rounded())) %"
    }

    /// "MicrophoneBuiltIn -> Receiver" in words.
    private func route(_ text: String) -> String {
        guard !text.isEmpty else { return L("Unknown") }
        let names = ["MicrophoneBuiltIn": "iPhone microphone", "Receiver": "earpiece", "Speaker": "speaker", "BluetoothHFP": "Bluetooth",
                     "BluetoothA2DPOutput": "Bluetooth (sound only)", "BluetoothLE": "Bluetooth", "Headphones": "headphones",
                     "MicrophoneWired": "headset microphone", "CarAudio": "car", "USBAudio": "USB audio"]
        let sides = text.components(separatedBy: " -> ").map { side in
            side.split(separator: "+").map { names[String($0)].map { L($0) } ?? String($0) }.joined(separator: " + ")
        }
        return sides.map { $0.isEmpty ? L("none") : $0 }.joined(separator: " → ")
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(L(title)) { Text(value).foregroundStyle(ArcRingPalette.secondaryOnPage).multilineTextAlignment(.trailing) }
            .foregroundStyle(ArcRingPalette.textOnPage)
    }
}

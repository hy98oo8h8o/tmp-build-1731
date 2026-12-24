import SwiftUI

/// Things the SIM phone says by itself: the carrier's answer to a code, and a late "that did not work".
struct SimPhoneHost: ViewModifier {
    @ObservedObject var sim: SimFeatures
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { sim.carrier != nil }, set: { if !$0, sim.carrier != nil { sim.closeCarrier() } })) {
                CarrierSheet(sim: sim).arcSurroundings()
            }
            .alert(L("SIM phone"), isPresented: Binding(get: { sim.notice != nil }, set: { if !$0 { sim.notice = nil } })) {
                Button(L("OK"), role: .cancel) {}
            } message: { Text(L(sim.notice ?? "")) }
    }
}

struct CarrierSheet: View {
    @ObservedObject var sim: SimFeatures
    @State private var answer = ""
    @State private var problem: String?
    @FocusState private var typing: Bool

    init(sim: SimFeatures) { self.sim = sim }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                IconButton(icon: "xmark", label: "Close") { sim.closeCarrier() }.padding(.leading, -12)
                Spacer()
            }
            if let session = sim.carrier {
                Text(ltr(session.code)).font(.arcBig(44)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1).minimumScaleFactor(0.4)
                    .padding(.top, 6).padding(.bottom, 18).accessibilityAddTraits(.isHeader)
                switch session.step {
                case .waiting:
                    HStack(spacing: 12) {
                        ProgressView().tint(ArcRingPalette.textOnPage)
                        Text(L("Waiting for your carrier…")).font(.arc(.body)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    }
                    Spacer(minLength: 0)
                case .reply(let text, let more):
                    ScrollView {
                        Text(text).font(.arc(.title3)).foregroundStyle(ArcRingPalette.textOnPage).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if more { reply }
                case .failed(let why):
                    Text(L(why)).font(.arc(.body)).foregroundStyle(ArcRingPalette.redOnPage)
                    Spacer(minLength: 0)
                }
                if let problem { Text(L(problem)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage).padding(.vertical, 8) }
            }
        }
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ArcBackground())
        .tint(ArcRingPalette.accent).preferredColorScheme(ArcLook.now.scheme)
        .presentationDetents([.medium, .large])
    }

    private var reply: some View {
        HStack(spacing: 10) {
            TextField("", text: $answer, prompt: Text(L("Your answer")).foregroundStyle(ArcRingPalette.secondaryOnPage))
                .font(.arc(.title3)).foregroundStyle(ArcRingPalette.textOnPage).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                .focused($typing).submitLabel(.send).onSubmit(send).frame(minHeight: 54).accessibilityLabel(L("Your answer"))
                .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.textOnPage).frame(height: 1.5) }
            Button(action: send) { GlassButtonLabel(title: L("Send")) }
                .buttonStyle(PressStyle()).frame(width: 110).disabled(answer.isEmpty).opacity(answer.isEmpty ? 0.4 : 1)
        }
        .padding(.top, 12)
        .onAppear { typing = true }
    }

    private func send() {
        guard !answer.isEmpty else { return }
        problem = sim.answerCarrier(answer)
        if problem == nil { answer = "" }
    }
}

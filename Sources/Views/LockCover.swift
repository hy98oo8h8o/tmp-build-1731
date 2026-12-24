import SwiftUI

/// Covers the app, sheets included, while it is locked or in the app switcher. Its window lies UNDER the call window:
/// a call can always be seen, answered and ended.
@MainActor
final class LockWindow {
    private var window: UIWindow?

    func update(active: Bool, session: CallSession) {
        let lock = AppLock.shared
        guard lock.isOn, lock.isLocked || !active else {
            window?.isHidden = true
            window = nil
            return
        }
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: LockCover(session: session).arcSurroundings())
        let made = UIWindow(windowScene: scene)
        made.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 0.5)
        made.overrideUserInterfaceStyle = ArcLook.now.dark ? .dark : .light
        made.rootViewController = host
        window = made
        scene.keyWindow?.endEditing(true)
        made.isHidden = false           // not the key window: the call screen may be in use
    }
}

private struct LockCover: View {
    @ObservedObject var session: CallSession
    @ObservedObject private var lock = AppLock.shared
    @State private var problem: String?
    @State private var asked = false

    init(session: CallSession) { self.session = session }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Text(verbatim: "ArcRing").font(.arcBig(54, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
            if lock.isLocked {
                Text(problem.map { L($0) } ?? L("Locked")).font(.arc(.title3)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 2)
            }
            Spacer()
            Spacer()
            VStack(spacing: 0) {
                CallStrip(session: session)
                Button { unlock() } label: {
                    Text(L("Unlock")).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnGlass)
                        .frame(maxWidth: .infinity, minHeight: 76).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).opacity(lock.isLocked ? 1 : 0).disabled(!lock.isLocked)
            }
            .glassSlab().padding(.horizontal, -28)
        }
        .padding(.horizontal, 28).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(ArcBackground())
        .preferredColorScheme(ArcLook.now.scheme)
        .task { await askOnce() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Task { await askOnce() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in asked = false }
    }

    /// By itself once per visit; never in the way of a call.
    private func askOnce() async {
        guard lock.isLocked, !asked, UIApplication.shared.applicationState == .active, session.call == nil else { return }
        asked = true
        problem = await lock.unlock()
    }

    private func unlock() { Task { problem = await lock.unlock() } }
}

import Combine
import Foundation
import LocalAuthentication
import UIKit

/// Face ID / passcode before H's texts and calls can be read. Off by default. It only says "locked"; the main screen puts a
/// cover on. Calls are never held up: they come through CallKit and the call window, which don't look at this.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()
    @Published private(set) var isOn: Bool
    @Published private(set) var isLocked: Bool
    /// How long ArcRing may be in the background before it locks.
    @Published var afterSeconds: Int { didSet { UserDefaults.standard.set(afterSeconds, forKey: "arcRingLockAfter") } }
    private var leftAt: TimeInterval?
    private var asking = false

    private init() {
        let on = UserDefaults.standard.bool(forKey: "arcRingLock")
        isOn = on
        isLocked = on
        afterSeconds = UserDefaults.standard.integer(forKey: "arcRingLockAfter")
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.left() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cameBack() }
        }
    }

    private func left() {
        leftAt = arcUptime()
        if isOn, afterSeconds == 0 { isLocked = true }            // now, so the picture in the app switcher is covered too
    }
    private func cameBack() {
        if isOn, let leftAt, arcUptime() - leftAt >= TimeInterval(afterSeconds) { isLocked = true }
        leftAt = nil
    }

    var kind: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return "Passcode"
        }
    }

    func setOn(_ on: Bool) async -> String? {
        guard on != isOn else { return nil }
        if let problem = await ask() { return problem }
        isOn = on
        isLocked = false
        UserDefaults.standard.set(on, forKey: "arcRingLock")
        return nil
    }

    func unlock() async -> String? {
        guard isLocked else { return nil }
        if let problem = await ask() { return problem }
        isLocked = false
        return nil
    }

    /// Face ID, with the iPhone's passcode as the way out: H can't be locked out by a mask.
    private func ask() async -> String? {
        guard !asking else { return "Already asking." }
        asking = true
        defer { asking = false }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return "Set a passcode in iPhone Settings first." }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: ArcLanguage.text("Unlock ArcRing")) ? nil : "Not unlocked."
        } catch { return "Not unlocked." }
    }
}

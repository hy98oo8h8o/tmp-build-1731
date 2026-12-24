import Foundation
import UserNotifications

/// "ArcRing stopped. Tap to reconnect."
///
/// A dead app cannot say that it died. So while ArcRing is alive it keeps ONE notification waiting five minutes ahead and
/// pushes it further away every two minutes. If the app is frozen or killed, nobody pushes it any more and iOS shows it,
/// once. Swiping the app away shows it right away.
@MainActor
final class SafetyNotice {
    nonisolated static let id = "arcring-stopped"
    private static let ahead: TimeInterval = 300
    private static let every: TimeInterval = 120
    private var lastSet: TimeInterval = -1000

    private func request(after seconds: TimeInterval) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = ArcLanguage.text("ArcRing stopped")
        content.body = ArcLanguage.text("Tap to reconnect. Until then, calls and texts from the SIM phone don't arrive here.")
        content.userInfo = ["reconnect": "1"]                     // no sound on purpose
        return UNNotificationRequest(identifier: Self.id, content: content,
                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false))
    }

    /// Alive: push the notice ahead. Cheap to call often.
    func refresh(force: Bool = false) {
        let now = arcUptime()
        guard force || now - lastSet > Self.every else { return }
        lastSet = now
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.id])
        center.add(request(after: Self.ahead), withCompletionHandler: nil)   // the same id replaces the waiting one
    }

    func cancel() {
        lastSet = -1000
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.id])
        center.removeDeliveredNotifications(withIdentifiers: [Self.id])
    }

    /// The app is being closed right now. Waits a moment, so the request has left this process before it is gone.
    func stoppedNow() {
        let done = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(request(after: 1)) { _ in done.signal() }
        _ = done.wait(timeout: .now() + 1.5)
    }
}

import Combine
import Foundation
import UserNotifications

/// Notifications for texts, like Messages: name, text, one group per person, Reply, Mark as Read, Copy Code.
@MainActor
final class TextNotices {
    nonisolated static let reply = "arcring.reply", read = "arcring.read", copy = "arcring.copy"
    private nonisolated static let prefix = "arcring.text"
    private var following: AnyCancellable?

    /// Must run at every process start, or iOS shows the notifications without their buttons.
    func register() {
        let answer = UNTextInputNotificationAction(identifier: Self.reply, title: ArcLanguage.text("Reply"), options: [],
                                                    textInputButtonTitle: ArcLanguage.text("Send"), textInputPlaceholder: ArcLanguage.text("Text message"))
        let seen = UNNotificationAction(identifier: Self.read, title: ArcLanguage.text("Mark as Read"), options: [])
        // Opens ArcRing: Apple does not document that an app may write to the clipboard from the background.
        let copy = UNNotificationAction(identifier: Self.copy, title: ArcLanguage.text("Copy Code"), options: [.foreground])
        var categories = Set<UNNotificationCategory>()
        for code in [false, true] {
            for canReply in [false, true] {
                let actions: [UNNotificationAction] = (code ? [copy] : []) + (canReply ? [answer] : []) + [seen]
                // With previews hidden iOS may show the name, but never a title that has the code in it.
                categories.insert(UNNotificationCategory(identifier: Self.category(code: code, canReply: canReply), actions: actions, intentIdentifiers: [],
                                                         hiddenPreviewsBodyPlaceholder: ArcLanguage.text("Text message"), options: code ? [] : [.hiddenPreviewsShowTitle]))
            }
        }
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    private static func category(code: Bool, canReply: Bool) -> String { prefix + (code ? ".code" : "") + (canReply ? ".reply" : "") }

    nonisolated static func isText(_ request: UNNotificationRequest) -> Bool { request.content.categoryIdentifier.hasPrefix(prefix) }

    /// `quiet`: shown, but without sound (the SIM phone sends this code as an iMessage too, and that one rings).
    func show(_ message: RelayMessage, name: String, code: String?, quiet: Bool) {
        let content = UNMutableNotificationContent()
        content.title = code.map { $0 + " · " + name } ?? name
        content.body = TextPreview.line(message.body)            // first words only; the code itself is in the title, the whole text in the app
        content.threadIdentifier = "text-" + PhoneNumbers.key(message.sender)
        content.categoryIdentifier = Self.category(code: code != nil, canReply: PhoneNumbers.isNumber(message.sender))
        content.userInfo = code.map { ["message": message.sender, "code": $0] } ?? ["message": message.sender]
        if !quiet { content.sound = .default }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil), withCompletionHandler: nil)
    }

    /// Opening a conversation marks its texts as seen; their notifications go away with that.
    func follow(_ bridge: BluetoothBridgeService) {
        following = ReadState.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self, weak bridge] _ in
            guard let self, let bridge, !bridge.isSample else { return }
            self.removeSeen(bridge)
        }
    }

    private func removeSeen(_ bridge: BluetoothBridgeService) {
        UNUserNotificationCenter.current().getDeliveredNotifications { [weak bridge] delivered in
            let ids = delivered.map(\.request).filter(Self.isText).map(\.identifier)
            guard !ids.isEmpty else { return }
            Task { @MainActor in
                guard let bridge else { return }
                let unread = Set(bridge.messages.filter(ReadState.shared.isUnread).map(\.id))
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids.filter { !unread.contains($0) })
            }
        }
    }
}

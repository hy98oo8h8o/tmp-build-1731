import SwiftUI
import AVFAudio
import UIKit

/// Runs at every process start, also when iOS starts ArcRing in the background without a screen (Shortcuts, beacon,
/// Bluetooth, a tapped notification). The bridge is made here, once.
@MainActor
final class ArcRingAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = BluetoothBridgeService.shared
        QuickAction.offer()
        ExportPage.sweep()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { QuickAction.shared.wanted = item.type }
        let made = UISceneConfiguration(name: nil, sessionRole: session.role)
        made.delegateClass = ArcSceneDelegate.self          // only for the actions on the Home Screen icon
        return made
    }

    /// iOS calls this when an app that is RUNNING in the background is swiped away. A frozen app gets no call;
    /// for that there is the notice that is always waiting (`SafetyNotice`).
    func applicationWillTerminate(_ application: UIApplication) {
        BluetoothBridgeService.shared.appWillTerminate()
    }
}

@main
struct PhoneRelayApp: App {
    @UIApplicationDelegateAdaptor(ArcRingAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            HomeView()
                .task {
                    // Ask for the microphone NOW, while the app is open. A call answered from the lock screen or
                    // the background can't show this prompt, and without it iOS hands the call silence.
                    if AVAudioApplication.shared.recordPermission == .undetermined {
                        _ = await AVAudioApplication.requestRecordPermission()
                    }
                }
        }
    }
}

import CoreLocation
import Foundation

/// EXPERIMENTAL. The SIM phone sends out an iBeacon signal while a call rings; iOS listens for it even when ArcRing is not
/// running, and starts ArcRing in the background when it appears. Needs Location "Always", because iOS counts beacons as
/// location. ArcRing never asks for a position and stores none.
@MainActor
final class BeaconWaker: NSObject {
    private static let regionID = "arcring.simphone.ringing"
    private static let uuidKey = "arcRingBeaconUUID"

    /// The SIM phone's signal appeared.
    var onWake: (() -> Void)?
    /// A plain sentence for the settings screen.
    var onStatus: ((String) -> Void)?

    private var manager: CLLocationManager?
    private var enabled = false
    private var asking = false
    private var lastWake: TimeInterval = -1000

    private var uuid: UUID? { UserDefaults.standard.string(forKey: Self.uuidKey).flatMap { UUID(uuidString: $0) } }

    /// `ask`: H turned the switch on just now, so the permission questions may appear.
    func enable(ask: Bool) {
        enabled = true
        asking = ask
        let manager: CLLocationManager
        if let existing = self.manager { manager = existing } else {
            manager = CLLocationManager()
            self.manager = manager
            manager.delegate = self                               // also delivers the event iOS started us for
        }
        update(manager)
    }

    func disable() {
        enabled = false
        asking = false
        // Regions outlive the app, so they are removed even when this run never used them.
        let manager = self.manager ?? CLLocationManager()
        for region in manager.monitoredRegions where region.identifier == Self.regionID { manager.stopMonitoring(for: region) }
        self.manager?.delegate = nil
        self.manager = nil
        onStatus?("Off")
    }

    /// From the SIM phone's optional `wake_beacon` packet.
    func learn(_ text: String) {
        guard let new = UUID(uuidString: text) else { return }
        if new != uuid { UserDefaults.standard.set(new.uuidString, forKey: Self.uuidKey) }
        if enabled, let manager { update(manager) }
    }

    private func update(_ manager: CLLocationManager) {
        guard enabled else { return }
        guard CLLocationManager.isMonitoringAvailable(for: CLBeaconRegion.self) else {
            onStatus?("This iPhone can't listen for the signal.")
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            onStatus?("Waiting for the Location permission.")
            if asking { manager.requestWhenInUseAuthorization() }
        case .authorizedWhenInUse:
            onStatus?("Needs Location set to Always: Settings > ArcRing > Location.")
            if asking { asking = false; manager.requestAlwaysAuthorization() }
        case .authorizedAlways:
            asking = false
            listen(manager)
        case .denied, .restricted:
            asking = false
            onStatus?("Location is off for ArcRing. Set it to Always: Settings > ArcRing > Location.")
        @unknown default:
            onStatus?("Location permission is unknown.")
        }
    }

    private func listen(_ manager: CLLocationManager) {
        guard let uuid else {
            onStatus?("Waiting for the SIM phone. It needs a newer ArcRing Bridge that can send the signal.")
            return
        }
        // Starting it again could swallow the very event that iOS started us for: leave a correct one alone.
        let ours = manager.monitoredRegions.filter { $0.identifier == Self.regionID }
        if !ours.contains(where: { ($0 as? CLBeaconRegion)?.uuid == uuid }) {
            ours.forEach { manager.stopMonitoring(for: $0) }
            let region = CLBeaconRegion(uuid: uuid, identifier: Self.regionID)
            region.notifyOnEntry = true
            region.notifyOnExit = true                            // iOS must notice it is gone before it can "enter" again
            region.notifyEntryStateOnDisplay = true               // second chance when the screen lights up
            manager.startMonitoring(for: region)
        }
        onStatus?("On (experimental)")
    }

    private func seen(_ region: CLRegion) {
        guard enabled, region.identifier == Self.regionID else { return }
        let now = arcUptime()
        guard now - lastWake > 10 else { return }                 // entry and state arrive together
        lastWake = now
        onWake?()
    }
}

extension BeaconWaker: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { update(manager) }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { seen(region) }

    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        if state == .inside { seen(region) }
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        onStatus?("iOS could not listen for the signal. Check that Bluetooth and Location are on.")
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

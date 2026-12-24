import AVFAudio
import CallKit
import Combine
import Foundation

/// The iPhone's own call system: lock-screen calls, the green call pill, and (most important) an audio session with
/// phone-call priority. EVERY call goes through it: incoming with the app open or closed, and outgoing.
/// `BluetoothBridgeService` owns the real call state; this class only translates.
@MainActor
final class RelayCallKitService: NSObject, ObservableObject {
    private let provider: CXProvider
    private let controller = CXCallController(queue: .main)
    private weak var bridge: BluetoothBridgeService?
    private var callIDs: [UUID: String] = [:]

    init(bridge: BluetoothBridgeService) {
        self.bridge = bridge
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.phoneNumber, .generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func owns(_ callID: String) -> Bool { key(for: callID) != nil }
    private func key(for callID: String) -> UUID? { callIDs.first(where: { $0.value == callID })?.key }

    private func update(for call: RelayCall) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = handle(call.callerNumber)
        update.localizedCallerName = call.callerName
        update.hasVideo = false
        update.supportsDTMF = true
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        return update
    }

    private func handle(_ number: String) -> CXHandle {
        // iOS wants the bare number (+ and digits) to recognise and call back the person.
        CXHandle(type: PhoneNumbers.isNumber(number) ? .phoneNumber : .generic, value: PhoneNumbers.dialable(number))
    }

    // MARK: telling iOS

    func reportIncoming(_ call: RelayCall) {
        guard !owns(call.id) else { return }
        let uuid = UUID()
        callIDs[uuid] = call.id
        provider.reportNewIncomingCall(with: uuid, update: update(for: call)) { [weak self] error in
            guard let error = error as NSError? else { return }
            Task { @MainActor in
                self?.callIDs.removeValue(forKey: uuid)
                let fallback = error.domain != CXErrorDomainIncomingCall || [0, 1].contains(error.code)
                self?.bridge?.callPresentationFailed(call, error: error, fallback: fallback)
            }
        }
    }

    /// Outgoing call. `perform CXStartCallAction` then dials; if iOS refuses, `otherwise` dials without CallKit.
    func startOutgoing(_ call: RelayCall, otherwise: @escaping @MainActor () -> Void) {
        let uuid = UUID()
        callIDs[uuid] = call.id
        let action = CXStartCallAction(call: uuid, handle: handle(call.callerNumber))
        request(action) { [weak self] ok in
            if ok { self?.provider.reportCall(with: uuid, updated: self?.update(for: call) ?? CXCallUpdate()) }
            else { self?.callIDs.removeValue(forKey: uuid); otherwise() }
        }
    }

    /// The other person picked up: iOS starts its call timer.
    func reportOutgoingConnected(_ callID: String) {
        guard let uuid = key(for: callID) else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    func requestAnswer(_ callID: String, otherwise: @escaping @MainActor () -> Void) {
        guard let uuid = key(for: callID) else { otherwise(); return }
        request(CXAnswerCallAction(call: uuid)) { ok in if !ok { otherwise() } }
    }

    func requestMute(_ on: Bool, callID: String) {
        guard let uuid = key(for: callID) else { return }
        request(CXSetMutedCallAction(call: uuid, muted: on)) { _ in }
    }

    /// Ended here, inside the app. The bridge service has already hung up; this only closes it for iOS.
    func requestEnd(_ callID: String) {
        guard let uuid = key(for: callID) else { return }
        request(CXEndCallAction(call: uuid)) { [weak self] ok in
            if !ok { self?.reportEnded(callID: callID, reason: .remoteEnded) }
        }
    }

    func reportEnded(callID: String, reason: CXCallEndedReason) {
        guard let uuid = key(for: callID) else { return }
        callIDs.removeValue(forKey: uuid)
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }

    /// The name became known after the call was shown.
    func refresh(_ call: RelayCall) {
        guard let uuid = key(for: call.id) else { return }
        provider.reportCall(with: uuid, updated: update(for: call))
    }

    /// The same line now shows another call (Add Call, or back to the first one).
    func transfer(from old: String, to call: RelayCall) {
        guard let uuid = key(for: old) else { return }
        callIDs[uuid] = call.id
        provider.reportCall(with: uuid, updated: update(for: call))
    }

    private func request(_ action: CXCallAction, done: @escaping @MainActor (Bool) -> Void) {
        controller.request(CXTransaction(action: action)) { error in
            let ok = error == nil
            Task { @MainActor in done(ok) }
        }
    }
}

extension RelayCallKitService: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        callIDs.removeAll()
        bridge?.callKitWasReset()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let id = callIDs[action.callUUID], bridge?.callKitStarted(id) == true else {
            callIDs.removeValue(forKey: action.callUUID)
            action.fail()
            return
        }
        CallAudioLink.shared.prepareSession()                     // set up before iOS activates it
        action.fulfill()
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let id = callIDs[action.callUUID], bridge?.callKitAnswered(id) == true else { action.fail(); return }
        CallAudioLink.shared.prepareSession()
        action.fulfill()                                          // iOS now activates the audio session (didActivate)
    }

    /// Always succeeds: whatever the link is doing, the call is over on this phone and the hang-up is retried.
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let id = callIDs.removeValue(forKey: action.callUUID)
        if let id { bridge?.callKitEnded(id) }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard callIDs[action.callUUID] != nil else { action.fail(); return }
        bridge?.callKitMuted(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        guard let id = callIDs[action.callUUID] else { action.fail(); return }
        for key in action.digits where "0123456789*#".contains(key) { bridge?.sendCallAction("dtmf:\(key)", callID: id) }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        bridge?.callKitAudioStarted(audioSession)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        bridge?.callKitAudioStopped()
    }
}

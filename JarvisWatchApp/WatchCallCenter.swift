import CallKit
import Foundation
import Observation
import PushKit
import UserNotifications

/// The Watch's own ring and call screen. PushKit wakes the app, CallKit shows the ring, and
/// the iPhone keeps the media: nothing here opens an audio session. A call answered here is
/// steered over the link (`WatchMessage.call`) and mirrored back by the phone
/// (`WatchCallState`). The in-app buttons and CallKit's own actions take the same paths.
@MainActor @Observable
final class WatchCallCenter {
    static let shared = WatchCallCenter()

    /// How long an unanswered call rings before the Watch calls it missed. The phone is not
    /// told: its own call may still be answered there.
    static let ringFor: Duration = .seconds(45)

    /// The call the Watch holds.
    struct Tracked: Equatable {
        let id: String
        /// Answered here, and now following the phone's call.
        var answeredHere = false
        /// The phone was already on this call when the Watch heard of it: no ring here, and no
        /// CallKit call of the Watch's own.
        var adopted = false
        /// The CallKit call, for one the Watch rang.
        var uuid: UUID?
        var state: WatchCallState

        /// Ringing, or following the phone's live call: the buttons are live either way.
        var isAnswered: Bool { answeredHere || adopted }
    }

    private(set) var tracked: Tracked?

    @ObservationIgnored private let provider: CXProvider
    @ObservationIgnored private let delegate: WatchCallDelegate
    @ObservationIgnored private var registry: PKPushRegistry?
    @ObservationIgnored private var redelivery = WatchCallRedelivery()
    @ObservationIgnored private var ringTask: Task<Void, Never>?
    /// The call rung last, so a mirror that finds it up on the iPhone says who answered it.
    @ObservationIgnored private var lastRungID: String?

    private init() {
        let configuration = CXProviderConfiguration()
        configuration.includesCallsInRecents = false
        configuration.supportedHandleTypes = [.generic]
        let provider = CXProvider(configuration: configuration)
        let delegate = WatchCallDelegate()
        provider.setDelegate(delegate, queue: nil)
        self.provider = provider
        self.delegate = delegate
        delegate.center = self
    }

    /// At launch: asks APNs for a VoIP token. The token goes to the phone (`WatchModel`), which
    /// gives it to the bridge; the ring itself arrives through the delegate.
    func start() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = delegate
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    // MARK: Ringing

    /// A VoIP push from the bridge, with the phone's `call_id` rules: a call seen ended
    /// lately is not rung again, the call already ringing is reported under its own uuid, and
    /// a second call while one is live is acknowledged and ended at once. `reported` runs once
    /// CallKit took the report, as watchOS requires of every VoIP push.
    func incomingPush(_ payload: [AnyHashable: Any], reported: @escaping () -> Void) {
        let callID = (payload["call_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? UUID().uuidString.prefix(8).description
        let reason = payload["reason"] as? String
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "JARVIS")
        update.localizedCallerName = "JARVIS"
        update.hasVideo = false
        update.supportsHolding = false
        switch redelivery.verdict(for: callID, ringingCallID: tracked?.id) {
        case .ring:
            ring(callID: callID, reason: reason, update: update, reported: reported)
        case .reportDuplicate where tracked?.uuid != nil:
            // The same call, already ringing: reported again under its uuid, which CallKit takes
            // as the duplicate it is, so the push still reaches CallKit.
            if let uuid = tracked?.uuid { provider.reportNewIncomingCall(with: uuid, update: update) { _ in reported() } }
        case .reportDuplicate, .reportEnded:
            bumpEnded(update, callID: callID, reported: reported)
        }
    }

    private func ring(callID: String, reason: String?, update: CXCallUpdate, reported: @escaping () -> Void) {
        let uuid = UUID()
        tracked = Tracked(id: callID, uuid: uuid,
                          state: WatchCallState(callID: callID, state: "ringing", muted: false, transcript: reason))
        lastRungID = callID
        provider.reportNewIncomingCall(with: uuid, update: update) { _ in reported() }
        ringTask = Task { [weak self] in
            try? await Task.sleep(for: Self.ringFor)
            guard !Task.isCancelled else { return }
            self?.missed(callID: callID)
        }
    }

    /// A call this Watch must not take (it just ended, or another is live): reported and ended
    /// at once, so the push still reaches CallKit and a late push for it never rings.
    private func bumpEnded(_ update: CXCallUpdate, callID: String, reported: @escaping () -> Void) {
        redelivery.rememberEnded(callID)
        let bumped = UUID()
        provider.reportNewIncomingCall(with: bumped, update: update) { [weak self] _ in
            Task { @MainActor in
                self?.provider.reportCall(with: bumped, endedAt: Date(), reason: .remoteEnded)
                reported()
            }
        }
    }

    /// Rang out. The phone is not told: the call may still be answered there.
    private func missed(callID: String) {
        guard let call = tracked, call.id == callID else { return }
        end(callID: callID, reason: .unanswered)
        let content = UNMutableNotificationContent()
        content.title = "JARVIS"
        content.body = String(localized: "Missed JARVIS call.")
        let notification = UNNotificationRequest(identifier: "jarvis.call.missed." + callID, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(notification, withCompletionHandler: nil)
    }

    /// PushKit gave the Watch a token: the phone hands it to the bridge.
    func pushTokenArrived(_ token: String) { WatchModel.shared.pushTokenUpdated(token) }

    // MARK: The owner's hand

    /// CallKit's answer: the Watch's call is taken, and the phone is asked to take the same
    /// answer action its own screen drives.
    fileprivate func answered(uuid: UUID) {
        guard let call = tracked, call.uuid == uuid, !call.answeredHere else { return }
        ringTask?.cancel()
        ringTask = nil
        tracked?.answeredHere = true
        tracked?.state = WatchCallState(callID: call.id, state: "connecting", muted: false, transcript: nil)
        WatchModel.shared.watchAnswered(callID: call.id)
    }

    /// The owner hung up, or declined, on the Watch: the phone's call ends the same way.
    func endedByUser() {
        guard let call = tracked else { return }
        end(callID: call.id, reason: call.isAnswered ? .remoteEnded : .declinedElsewhere)
        WatchModel.shared.watchEnded(callID: call.id)
    }

    /// The Watch's mute button: the phone's mute is the one that counts, and its mirror shows it.
    func userToggledMute() {
        guard let call = tracked else { return }
        setMuted(!call.state.muted)
    }

    /// CallKit's mute action, from the system's own call controls.
    func setMuted(_ muted: Bool) {
        guard let call = tracked, call.isAnswered, muted != call.state.muted else { return }
        WatchModel.shared.setCallMuted(callID: call.id, muted: muted)
    }

    /// CallKit dropped everything it held: the Watch's call is over here too. The phone's call
    /// may live on; the next mirror of it shows on the home as a call in progress.
    func reset() {
        guard let call = tracked else { return }
        ringTask?.cancel()
        ringTask = nil
        redelivery.rememberEnded(call.id)
        tracked = nil
    }

    // MARK: The phone's word

    /// The phone's mirror of its call. Only the call the Watch holds is read: another id is
    /// another call, and a stale "idle" cannot end a fresh ring. A call the phone is already on
    /// is shown without a ring.
    func mirror(_ state: WatchCallState) {
        guard let id = state.callID else { return }
        guard let call = tracked else {
            if state.isUp {
                tracked = Tracked(id: id, adopted: true, uuid: nil, state: state)
                if lastRungID == id {
                    lastRungID = nil
                    WatchModel.shared.notice = String(localized: "Answered on iPhone.")
                }
            } else if lastRungID == id, state.isEnded {
                lastRungID = nil
            }
            return
        }
        guard call.id == id else { return }
        tracked?.state = state
        if state.isEnded {
            if state.state.hasPrefix("failed: ") {
                WatchModel.shared.notice = String(localized: "Call failed: \(String(state.state.dropFirst("failed: ".count)))")
                end(callID: id, reason: .failed)
            } else {
                end(callID: id, reason: call.isAnswered ? .remoteEnded : .declinedElsewhere)
            }
        } else if !call.isAnswered, state.isUp {
            // Answered on the iPhone: its speaker has the call, so the Watch's ring stops.
            end(callID: id, reason: .answeredElsewhere)
            WatchModel.shared.notice = String(localized: "Answered on iPhone.")
        }
    }

    /// The bridge's `call/ended` push: the phone answered or declined, so the ring stops. A
    /// push that comes before its ring, or after, keeps that call from ringing. Whether the
    /// iPhone answered shows with the phone's next mirror.
    func callEndedPush(callID: String) {
        guard let call = tracked, call.id == callID else {
            redelivery.rememberEnded(callID)
            return
        }
        end(callID: callID, reason: call.isAnswered ? .remoteEnded : .declinedElsewhere)
    }

    /// The phone did not take the Watch's answer: it is on another call, or done with this one.
    func phoneDeclinedAnswer(callID: String) {
        guard let call = tracked, call.id == callID else { return }
        end(callID: callID, reason: .failed)
        WatchModel.shared.notice = String(localized: "The iPhone could not take this call.")
    }

    /// The phone was out of reach when the Watch answered: the call could not be taken here.
    func phoneOutOfReach(callID: String) {
        guard let call = tracked, call.id == callID else { return }
        end(callID: callID, reason: .failed)
        WatchModel.shared.notice = String(localized: "iPhone not in reach — the call could not be answered here.")
    }

    // MARK: Ending

    /// Ends the Watch's call with CallKit, and remembers the id so a late push never rings it.
    private func end(callID: String, reason: CXCallEndedReason) {
        guard let call = tracked, call.id == callID else { return }
        ringTask?.cancel()
        ringTask = nil
        if let uuid = call.uuid { provider.reportCall(with: uuid, endedAt: Date(), reason: reason) }
        redelivery.rememberEnded(callID)
        tracked = nil
    }
}

/// CallKit's and PushKit's object. Their callbacks come on their own queues; each hops to the
/// center on the main actor, as the phone's `CallManager` does. What crosses the hop is read
/// off the action first, so no non-Sendable object travels.
private final class WatchCallDelegate: NSObject, CXProviderDelegate, PKPushRegistryDelegate {
    weak var center: WatchCallCenter?

    // MARK: PushKit

    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        let token = credentials.token.map { String(format: "%02x", $0) }.joined()
        guard !token.isEmpty else { return }
        Task { @MainActor [center = center] in center?.pushTokenArrived(token) }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        // A new token follows, and the phone is told with it.
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else {
            completion()
            return
        }
        // The completion is a plain callback the system waits on, called once CallKit took the
        // report; bound before the hop, as the phone binds it.
        nonisolated(unsafe) let reported = completion
        nonisolated(unsafe) let dictionary = payload.dictionaryPayload
        Task { @MainActor [center = center] in center?.incomingPush(dictionary, reported: reported) }
    }

    // MARK: CallKit

    func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor [center = center] in center?.reset() }
    }

    /// Fulfilled at once: the system's ring must not wait on the phone taking the answer.
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let uuid = action.callUUID
        action.fulfill()
        Task { @MainActor [center = center] in center?.answered(uuid: uuid) }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        action.fulfill()
        Task { @MainActor [center = center] in center?.endedByUser() }
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let muted = action.isMuted
        action.fulfill()
        Task { @MainActor [center = center] in center?.setMuted(muted) }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) { action.fail() }
}

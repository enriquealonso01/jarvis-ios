import Foundation
import WatchConnectivity

/// The slice of `WCSession` the Watch's link uses, so the rest reads without a session in hand.
@MainActor
protocol PhoneLinkSession: AnyObject {
    var activationState: WCSessionActivationState { get }
    var isReachable: Bool { get }
    func activate(delegate: WCSessionDelegate)
    /// `message` now: `reply` carries what the phone answered, or `failure` why it could not go.
    func send(_ message: [String: Any], reply: @escaping ([String: Any]) -> Void, failure: @escaping (any Error) -> Void)
    /// `message` when the phone is next in reach, in order (`transferUserInfo`).
    func queue(_ message: [String: Any])
    /// `file` when the phone is next in reach (`transferFile`): the system holds it, and delivers it
    /// to an iPhone app that is not running, whatever becomes of this one.
    func transfer(_ file: URL, metadata: [String: Any])
    /// How many files the system still holds for the phone.
    var filesWaiting: Int { get }
}

extension WCSession: PhoneLinkSession {
    func activate(delegate: WCSessionDelegate) {
        self.delegate = delegate
        activate()
    }

    func send(_ message: [String: Any], reply: @escaping ([String: Any]) -> Void, failure: @escaping (any Error) -> Void) {
        sendMessage(message, replyHandler: reply, errorHandler: failure)
    }

    func queue(_ message: [String: Any]) { transferUserInfo(message) }

    func transfer(_ file: URL, metadata: [String: Any]) { transferFile(file, metadata: metadata) }

    var filesWaiting: Int { outstandingFileTransfers.count }
}

enum WatchLinkError: Error {
    /// No WatchConnectivity on this device.
    case noLink
    /// The session has not finished activating: reachability is not known yet.
    case notActivated
}

/// The Watch's half of the link to the iPhone (`PhoneWatchLink` there). The phone answers every
/// message in the reply, so a message is one round trip. What the phone sends on its own, a
/// snapshot or its call state, arrives through `onMessage`.
@MainActor
final class WatchPhoneLink: NSObject, WCSessionDelegate {
    private let session: (any PhoneLinkSession)?
    private(set) var isActivated = false
    /// An activation has completed once, so `isActivated` says all there is to know.
    private var activationSettled = false
    private var activationWaiters: [CheckedContinuation<Void, Never>] = []
    /// The session finished activating: reachability is known from here on.
    var onActivated: (() -> Void)?
    /// A message the phone sent on its own.
    var onMessage: ((WatchMessage) -> Void)?
    /// The system delivered a clip, or gave up on it: the clip, and the error in a few words.
    var onClipTransferred: ((WatchClip, String?) -> Void)?
    /// The phone came into reach, or left it. Also called once activation completes.
    var onReachability: ((Bool) -> Void)?

    init(session: (any PhoneLinkSession)?) {
        self.session = session
        super.init()
    }

    /// Reachability only means something once the session is activated; until then it is false.
    var isReachable: Bool {
        session?.activationState == .activated && session?.isReachable == true
    }

    func activate() { session?.activate(delegate: self) }

    /// Returns once the session finished activating, so `isReachable` means something. A
    /// notification's action can cold-launch the app before it has.
    func whenActivated() async {
        guard session != nil, !activationSettled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            activationWaiters.append(continuation)
        }
    }

    /// Sends `message` and returns what the phone answered, or throws when it could not go.
    func send(_ message: WatchMessage) async throws -> WatchMessage? {
        guard let session else { throw WatchLinkError.noLink }
        guard isActivated else { throw WatchLinkError.notActivated }
        let dictionary = message.dictionary
        let reply: [String: Any] = try await withCheckedThrowingContinuation { continuation in
            session.send(dictionary,
                         reply: { continuation.resume(returning: $0) },
                         failure: { continuation.resume(throwing: $0) })
        }
        return WatchMessage(dictionary: reply)
    }

    /// A message that wants no answer, queued by the system (`transferUserInfo`): delivered in
    /// order, at once when the phone is in reach and otherwise when it is next, even to an
    /// iPhone app that is not running. False when nothing could take it: no link, or the
    /// session not activated yet.
    @discardableResult
    func post(_ message: WatchMessage) -> Bool {
        guard let session, isActivated else { return false }
        session.queue(message.dictionary)
        return true
    }

    /// Hands a recorded note to the system for the phone. False when nothing could take it: no
    /// link, or a session that did not activate.
    func transfer(_ clip: WatchClip, file: URL) -> Bool {
        guard let session, isActivated else { return false }
        session.transfer(file, metadata: clip.metadata)
        return true
    }

    /// Clips the system still holds for the phone.
    var clipsWaiting: Int { isActivated ? session?.filesWaiting ?? 0 : 0 }

    private func activationCompleted(_ state: WCSessionActivationState) {
        activationSettled = true
        isActivated = state == .activated
        onActivated?()
        onReachability?(isReachable)
        let waiters = activationWaiters
        activationWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

// MARK: - WCSessionDelegate (the conformance is on the class)

extension WatchPhoneLink {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: (any Error)?) {
        Task { @MainActor in self.activationCompleted(activationState) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.onReachability?(self.isReachable) }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        let file = fileTransfer.file
        let clip = WatchClip(metadata: file.metadata, fileName: file.fileURL.lastPathComponent)
        let failure = (error as NSError?).map { "\($0.domain) \($0.code)" }
        Task { @MainActor in self.onClipTransferred?(clip, failure) }
    }

    /// What the phone sent on its own: its reply to a queued message, or a state it pushes.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) { receive(message) }
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) { receive(userInfo) }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }

    private nonisolated func receive(_ dictionary: [AnyHashable: Any]) {
        guard let message = WatchMessage(dictionary: dictionary) else { return }
        Task { @MainActor in self.onMessage?(message) }
    }
}

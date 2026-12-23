import Foundation
import Observation

/// Why there is no live picture.
public enum LiveEnd: Equatable, Sendable {
    /// In the server's words.
    case refused(String)
    case agentOffline
    /// The camera did not send in time.
    case late
    case failed

    /// Nil when another try may help.
    init?(_ refusal: LiveRefusal) {
        guard [403, 409, 422].contains(refusal.status) else { return nil }
        if refusal.status == 403 {
            self = .failed
        } else if refusal.error == "agent_offline" {
            self = .agentOffline
        } else if let message = refusal.message, !message.isEmpty {
            self = .refused(message)
        } else {
            return nil
        }
    }

    public var message: String {
        switch self {
        case .refused(let message): message
        case .agentOffline: "The agent of this camera is offline."
        case .late: "The camera did not answer in time."
        case .failed: "The camera could not be opened."
        }
    }
}

/// The live picture of one camera. It has sessions on the server only between `start` and `stop`.
@MainActor @Observable
public final class LiveCamera {
    public enum State: Equatable, Sendable {
        case connecting
        case live
        /// The picture was there, or the connection was. The app tries to get it back as long as the user watches.
        case reconnecting
        /// It had a picture since it was opened.
        case ended(LiveEnd)
        /// There was no picture since it was opened.
        case notOpened(LiveEnd)
        /// The installation has no live view.
        case off

        public var title: String {
            switch self {
            case .connecting: "Connecting"
            case .live: "Live"
            case .reconnecting: "Reconnecting"
            case .ended: "Ended"
            case .notOpened: "Not opened"
            case .off: "Off"
            }
        }

        /// What stands on the screen. Nil where only the sentence does.
        public var word: String? {
            switch self {
            case .connecting, .live, .reconnecting, .ended: title
            case .notOpened, .off: nil
            }
        }

        public var message: String? {
            switch self {
            case .connecting, .live, .reconnecting: nil
            case .ended(let end), .notOpened(let end): end.message
            case .off: "Live view is turned off on this installation."
            }
        }

        /// Only the user can open it again.
        fileprivate var isOver: Bool {
            switch self {
            case .ended, .notOpened: true
            case .connecting, .live, .reconnecting, .off: false
            }
        }
    }

    /// Before each try to get the picture back. The last one is for all that follow.
    private static let pauses: [Duration] = [1, 2, 4, 8, 16, 30].map { .seconds($0) }
    /// After so much picture the tries count from the start again.
    private static let steadyTime: Duration = .seconds(30)

    public private(set) var state: State
    /// The next try to get the picture back comes after a pause.
    private var isWaiting = false
    /// What the view shows. It has a picture when the state is `live`.
    public private(set) var connection: (any LiveConnection)?
    /// The size of the picture on the screen. Counts from the next connection on.
    @ObservationIgnored public var tile = PixelSize(width: 1280, height: 720)

    @ObservationIgnored private let camera: String
    @ObservationIgnored private let sessions: LiveSessions
    @ObservationIgnored private var isWatched = false
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Of the current try. Nil while there is none, also when the last one is still being closed.
    @ObservationIgnored private var session: LiveSession?
    @ObservationIgnored private var hadPicture = false
    @ObservationIgnored private var tries = 0
    /// Before the next try.
    @ObservationIgnored private var pause = Duration.zero
    @ObservationIgnored private var pausing: Task<Void, any Error>?
    @ObservationIgnored private var liveSince: ContinuousClock.Instant?

    public init(_ camera: String, isOff: Bool = false, sessions: LiveSessions) {
        self.camera = camera
        self.sessions = sessions
        state = isOff ? .off : .connecting
    }

    // MARK: The user

    /// The user sees the camera. What is over stays so until `retry`.
    public func start() {
        guard !isWatched else { return }
        isWatched = true
        if isActive { open() }
    }

    /// It has a picture, or is on the way to one.
    private var isActive: Bool { [.connecting, .live, .reconnecting].contains(state) }

    /// The user leaves the camera.
    public func stop() {
        isWatched = false
        isSuspended = false
        giveUp()
    }

    /// Whether `retry` does something.
    public var canRetry: Bool { state.isOver || isWaiting }

    /// Opens the camera again when it is over, or tries now to get the picture back.
    public func retry() {
        if isWatched, state.isOver { open() } else { endPause() }
    }

    /// The app is off the screen.
    public func suspend() {
        guard isWatched, isActive else { return }
        isSuspended = true
        giveUp()
    }

    /// The app is back.
    public func resume() {
        if isSuspended { open() }
    }

    /// The phone is on another network, where the connection does not go on, or has one again.
    public func networkChanged() {
        if isWaiting { return endPause() }
        guard let session, !session.isLost else { return }
        session.lose()
        tries = 0
        reconnect()
    }

    private func giveUp() {
        work?.cancel()
        work = nil
        session = nil
        isWaiting = false
        connection = nil
        if isActive { state = .connecting }
    }

    // MARK: The connection

    private func open() {
        isSuspended = false
        state = .connecting
        hadPicture = false
        tries = 0
        liveSince = nil
        work = sessions.run(camera) { await self.keepOpen() }
    }

    /// Opens sessions one after the other until the user leaves, or until it makes no sense any more.
    private func keepOpen() async {
        while await sessions.take() {
            await sessions.untilAllowed()
            guard !Task.isCancelled else { return sessions.giveBack() }
            let session = LiveSession(camera, sessions) { [weak self] in self?.happened(in: $0, $1) }
            self.session = session
            let ending = await session.run(tile: sessions.isMetered ? tile.fitted(into: .metered) : tile)
            if !Task.isCancelled { ended(ending, busyUntil: session.busyUntil) }
            // The user knows already what happened.
            await session.close()
            sessions.giveBack()
            guard !Task.isCancelled, state == .reconnecting else { return }
            await waitForNextTry()
            guard !Task.isCancelled else { return }
        }
    }

    /// Returns early when the user or the network ends the pause, which they may have done already.
    private func waitForNextTry() async {
        guard isWaiting else { return }
        let pausing = Task { [sessions, pause] in try await sessions.time.sleep(pause) }
        self.pausing = pausing
        await withTaskCancellationHandler {
            _ = await pausing.result
        } onCancel: {
            pausing.cancel()
        }
        if !Task.isCancelled { isWaiting = false }
    }

    private func endPause() {
        guard isWaiting else { return }
        isWaiting = false
        tries = 0
        pausing?.cancel()
    }

    private func happened(in session: LiveSession, _ event: LiveEvent) {
        guard session === self.session else { return }
        switch event {
        case .localCandidate, .connected: break
        case .firstFrame:
            state = .live
            hadPicture = true
            liveSince = liveSince ?? sessions.time.now()
        case .failed:
            session.lose()
            return reconnect(busyUntil: session.busyUntil)
        }
        if connection !== session.connection { connection = session.connection }
    }

    private func ended(_ ending: LiveSession.Ending, busyUntil: ContinuousClock.Instant?) {
        session = nil
        connection = nil
        switch ending {
        // Known since it happened.
        case .lost: break
        case .off: state = .off
        case .ended(let end): finish(end)
        case .late, .failed:
            if state != .connecting { return reconnect(busyUntil: busyUntil) }
            finish(ending == .late ? .late : .failed)
        }
    }

    private func finish(_ end: LiveEnd) { state = hadPicture ? .ended(end) : .notOpened(end) }

    /// Not before the time that a busy server asked for.
    private func reconnect(busyUntil: ContinuousClock.Instant? = nil) {
        let now = sessions.time.now()
        if let liveSince, now - liveSince >= Self.steadyTime { tries = 0 }
        liveSince = nil
        connection = nil
        let usual = Self.pauses[min(tries, Self.pauses.count - 1)]
        pause = sessions.spread(usual, asked: max((busyUntil ?? now) - now, .zero))
        tries += 1
        state = .reconnecting
        isWaiting = true
    }
}

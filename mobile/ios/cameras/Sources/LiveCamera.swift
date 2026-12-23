import Foundation
import Observation

/// Why live view has ended.
public enum LiveEnd: Equatable, Sendable {
    /// In the server's words.
    case refused(String)
    case agentOffline
    /// The user watches as many cameras as they may.
    case full
    /// The camera did not send in time.
    case late
    /// It was there, and the app could not get it back.
    case lost
    case failed

    /// Nil when the server does not say what the user could do.
    init?(_ refusal: LiveRefusal) {
        guard [409, 422].contains(refusal.status) else { return nil }
        if refusal.error == "agent_offline" {
            self = .agentOffline
        } else if let message = refusal.message, !message.isEmpty {
            self = .refused(message)
        } else if refusal.error == "live_budget_exhausted" {
            self = .full
        } else {
            return nil
        }
    }

    public var message: String {
        switch self {
        case .refused(let message): message
        case .agentOffline: "The agent of this camera is offline."
        case .full: "You are already watching as many live cameras as you are allowed. Close one to open another."
        case .late: "The camera did not answer in time."
        case .lost: "The connection was lost."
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
        /// The picture was there, or the connection was. It comes back by itself, or ends.
        case reconnecting
        case ended(LiveEnd)
        /// The installation has no live view.
        case off

        public var title: String {
            switch self {
            case .connecting: "Connecting"
            case .live: "Live"
            case .reconnecting: "Reconnecting"
            case .ended: "Ended"
            case .off: "Off"
            }
        }

        public var message: String? {
            switch self {
            case .connecting, .live, .reconnecting: nil
            case .ended(let end): end.message
            case .off: "Live view is turned off on this installation."
            }
        }
    }

    /// Before each try to get the picture back.
    private static let pauses: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
    /// After so much picture the tries count from the start again.
    private static let steadyTime: Duration = .seconds(30)

    public private(set) var state: State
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
    @ObservationIgnored private var tries = 0
    @ObservationIgnored private var liveSince: ContinuousClock.Instant?

    public init(_ camera: String, isOff: Bool = false, sessions: LiveSessions) {
        self.camera = camera
        self.sessions = sessions
        state = isOff ? .off : .connecting
    }

    // MARK: The user

    /// The user sees the camera. What has ended stays so until `retry`.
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

    /// Opens the camera again after it has ended.
    public func retry() {
        if isWatched, case .ended = state { open() }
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

    /// The phone is on another network, where the connection does not go on.
    public func networkChanged() {
        if let session { lose(session) }
    }

    private func giveUp() {
        work?.cancel()
        work = nil
        session = nil
        connection = nil
        if isActive { state = .connecting }
    }

    // MARK: The connection

    private func open() {
        isSuspended = false
        state = .connecting
        tries = 0
        liveSince = nil
        work = sessions.run(camera) { await self.keepOpen() }
    }

    /// Opens sessions one after the other until the user leaves, or until it makes no sense any more.
    private func keepOpen() async {
        while true {
            guard sessions.take() else {
                state = .ended(.full)
                return
            }
            let session = LiveSession(camera, sessions) { [weak self] in self?.happened(in: $0, $1) }
            self.session = session
            let ending = await session.run(tile: sessions.isMetered ? tile.fitted(into: .metered) : tile)
            if !Task.isCancelled { ended(ending) }
            // The user knows already what happened.
            await session.close()
            sessions.giveBack()
            guard !Task.isCancelled, state == .reconnecting else { return }
            do { try await sessions.time.sleep(Self.pauses[tries - 1]) } catch { return }
            guard !Task.isCancelled else { return }
        }
    }

    private func happened(in session: LiveSession, _ event: LiveEvent) {
        guard session === self.session else { return }
        switch event {
        case .localCandidate, .connected: break
        case .firstFrame:
            state = .live
            liveSince = liveSince ?? sessions.time.now()
        case .failed: return lose(session)
        }
        if connection !== session.connection { connection = session.connection }
    }

    private func lose(_ session: LiveSession) {
        guard !session.isLost else { return }
        session.lose()
        reconnect()
    }

    private func ended(_ ending: LiveSession.Ending) {
        session = nil
        connection = nil
        switch ending {
        // Known since it happened.
        case .lost: break
        case .off: state = .off
        case .ended(let end): state = .ended(end)
        case .failed: if tries == 0 { state = .ended(.failed) } else { reconnect() }
        }
    }

    private func reconnect() {
        if let liveSince, sessions.time.now() - liveSince >= Self.steadyTime { tries = 0 }
        liveSince = nil
        connection = nil
        if tries < Self.pauses.count {
            tries += 1
            state = .reconnecting
        } else {
            state = .ended(.lost)
        }
    }
}

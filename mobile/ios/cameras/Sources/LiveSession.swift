import Foundation
import ServiceRadarDashboards

/// One relay with its viewer: opens both, connects the phone, and closes both.
@MainActor final class LiveSession {
    /// How it ended, or why it did not start.
    enum Ending: Error, Equatable {
        /// Trying again changes nothing.
        case ended(LiveEnd)
        case off
        /// A request did not work.
        case failed
        /// The connection failed, or the phone is on another network.
        case lost
    }

    /// For the camera to start, and then for its first picture.
    private static let patience: Duration = .seconds(30)
    /// Between two requests that ask whether something is there.
    private static let pause: Duration = .milliseconds(500)

    /// What the user watches. Nil before the server's offer, and after the end.
    private(set) var connection: (any LiveConnection)?
    private(set) var isLost = false

    private let camera: String
    private let sessions: LiveSessions
    private let onEvent: @MainActor (LiveSession, LiveEvent) -> Void
    private var steps: Task<Ending, Never>?
    private var relay: String?
    private var viewer: String?
    /// The phone's addresses that the server does not have yet. It takes none before the answer.
    private var candidates: [IceCandidate] = []
    private var isAnswered = false
    private var isConnected = false
    private var hasPicture = false
    private var sending: Task<Void, Never>?

    /// `onEvent` gets what the connection says, also from inside `run`.
    init(_ camera: String, _ sessions: LiveSessions, onEvent: @escaping @MainActor (LiveSession, LiveEvent) -> Void) {
        self.camera = camera
        self.sessions = sessions
        self.onEvent = onEvent
    }

    /// Goes on until the session is lost or the calling task is cancelled. `close` must follow.
    func run(tile: PixelSize) async -> Ending {
        let steps = Task { () async -> Ending in
            do throws(Ending) {
                try await open(tile)
                return await untilCancelled()
            } catch { return error }
        }
        self.steps = steps
        let ending = await withTaskCancellationHandler {
            await steps.value
        } onCancel: {
            steps.cancel()
        }
        return isLost ? .lost : ending
    }

    func lose() {
        isLost = true
        steps?.cancel()
    }

    /// Closes what was opened. A request that fails is sent once more, and then the server's lease ends it.
    func close() async {
        connection?.close()
        connection = nil
        sending?.cancel()
        guard let relay else { return }
        let (api, viewer) = (sessions.api, viewer)
        // A task of its own, because the one that calls is often cancelled.
        await Task {
            if let viewer {
                await Self.twice { () async throws(LiveFailure) in try await api.closeViewer(viewer, of: relay) }
            }
            await Self.twice { () async throws(LiveFailure) in try await api.closeRelay(relay) }
        }.value
    }

    private nonisolated static func twice(_ close: @Sendable () async throws(LiveFailure) -> Void) async {
        do throws(LiveFailure) { try await close() } catch {
            // It is closed already, or nobody can close it any more.
            if case .refused(let refusal) = error, refusal.status == 404 { return }
            if error == .request(.sessionEnded) { return }
            try? await close()
        }
    }

    // MARK: Opening

    private func open(_ tile: PixelSize) async throws(Ending) {
        let relay = try await openRelay(tile)
        self.relay = relay.id
        let opened = sessions.time.now()
        try await waitUntilReady(relay, until: opened + Self.patience)
        let viewer = try await openViewer(of: relay.id, until: opened + Self.patience)
        self.viewer = viewer.id
        try stopIfCancelled()
        let offered = sessions.time.now()
        try await connect(viewer, of: relay.id)
        try await waitForPicture(viewer, of: relay.id, until: offered + Self.patience)
    }

    private func openRelay(_ tile: PixelSize) async throws(Ending) -> Relay {
        let (api, camera) = (sessions.api, camera)
        await sessions.startAsking()
        defer { sessions.stopAsking() }
        try stopIfCancelled()
        let budget = try await kept { () async throws(LiveFailure) in try await api.liveBudget() }
        if let budget, budget.available < 1 { throw .ended(.full) }
        try stopIfCancelled()
        return try await kept { () async throws(LiveFailure) in try await api.openRelay(to: camera, tile: tile) }
    }

    private func waitUntilReady(_ relay: Relay, until deadline: ContinuousClock.Instant) async throws(Ending) {
        var relay = relay
        while true {
            try stopIfCancelled()
            if !relay.hasLiveView { throw .off }
            switch relay.state {
            case .ready: return
            case .closing, .closed, .failed: throw relay.failure == "agent_offline" ? .ended(.agentOffline) : .failed
            case .pending: break
            }
            try await pause(until: deadline)
            do throws(LiveFailure) { relay = try await sessions.api.relay(relay.id) } catch {
                switch error {
                // The next request may get through.
                case .request(.offline), .request(.serverUnavailable), .request(.cancelled): break
                case .refused(let refusal) where refusal.status == 429 || refusal.status >= 500: break
                default: throw Ending(error)
                }
            }
        }
    }

    /// Meanwhile the server finds its addresses, one after the other.
    private func waitForPicture(
        _ viewer: Viewer, of relay: String, until deadline: ContinuousClock.Instant
    ) async throws(Ending) {
        var isComplete = viewer.remote.isComplete
        while !hasPicture {
            try await pause(until: deadline)
            guard !isComplete, !isConnected else { continue }
            // Without the rest it may connect too.
            guard let more = try? await sessions.api.remoteCandidates(for: viewer.id, of: relay) else { continue }
            try stopIfCancelled()
            connection?.addRemoteCandidates(more.candidates)
            isComplete = more.isComplete
        }
    }

    private func openViewer(of relay: String, until deadline: ContinuousClock.Instant) async throws(Ending) -> Viewer {
        let api = sessions.api
        while true {
            try stopIfCancelled()
            let answer = await Task { () async -> Result<Viewer, LiveFailure> in
                do throws(LiveFailure) { return .success(try await api.openViewer(of: relay)) } catch {
                    return .failure(error)
                }
            }.value
            switch answer {
            case .success(let viewer): return viewer
            // The relay says that it is ready a moment before viewers can join it.
            case .failure(.refused(let refusal))
            where ["relay_session_activating", "relay_session_not_found"].contains(refusal.error):
                try await pause(until: deadline)
            case .failure(let failure): throw Ending(failure)
            }
        }
    }

    private func connect(_ viewer: Viewer, of relay: String) async throws(Ending) {
        let connection = sessions.connect(viewer.iceServers) { [weak self] in self?.happened($0) }
        self.connection = connection
        let api = sessions.api
        let answer: String
        do { answer = try await connection.answer(offer: viewer.offer) } catch { throw .failed }
        try stopIfCancelled()
        connection.addRemoteCandidates(viewer.remote.candidates)
        try await kept { () async throws(LiveFailure) in
            try await api.send(answer: answer, to: viewer.id, of: relay)
        }
        isAnswered = true
        sendCandidates()
    }

    private func happened(_ event: LiveEvent) {
        guard connection != nil, !isLost else { return }
        switch event {
        case .connected: isConnected = true
        case .firstFrame: (isConnected, hasPicture) = (true, true)
        case .localCandidate(let candidate):
            candidates.append(candidate)
            sendCandidates()
        case .failed: break
        }
        onEvent(self, event)
    }

    private func sendCandidates() {
        guard isAnswered, sending == nil, !candidates.isEmpty, let relay, let viewer else { return }
        let api = sessions.api
        sending = Task {
            while !candidates.isEmpty, !Task.isCancelled {
                let batch = Array(candidates.prefix(CamerasAPI.mostCandidates))
                candidates.removeFirst(batch.count)
                // One address less can still connect.
                try? await api.send(candidates: batch, to: viewer, of: relay)
            }
            sending = nil
        }
    }

    // MARK: Waiting

    /// The request goes on when the session is given up, because what it opens must be closed.
    private func kept<Value: Sendable>(
        _ request: @escaping @Sendable () async throws(LiveFailure) -> Value
    ) async throws(Ending) -> Value {
        let answer = await Task { () async -> Result<Value, LiveFailure> in
            do throws(LiveFailure) { return .success(try await request()) } catch { return .failure(error) }
        }.value
        do throws(LiveFailure) { return try answer.get() } catch { throw Ending(error) }
    }

    private func stopIfCancelled() throws(Ending) {
        if Task.isCancelled { throw .lost }
    }

    private func pause(until deadline: ContinuousClock.Instant) async throws(Ending) {
        if sessions.time.now() >= deadline { throw .ended(.late) }
        do { try await sessions.time.sleep(Self.pause) } catch { throw .lost }
    }

    private func untilCancelled() async -> Ending {
        let (never, end) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        withExtendedLifetime(end) {}
        return .lost
    }
}

extension LiveSession.Ending {
    fileprivate init(_ failure: LiveFailure) {
        self =
            if case .refused(let refusal) = failure, let end = LiveEnd(refusal) { .ended(end) } else { .failed }
    }
}

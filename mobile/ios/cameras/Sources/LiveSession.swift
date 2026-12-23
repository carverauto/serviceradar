import Foundation
import ServiceRadarDashboards

/// One relay with its viewer: opens both, connects the phone, and closes both.
@MainActor final class LiveSession {
    /// How it ended, or why it did not start.
    enum Ending: Error, Equatable {
        /// Trying again changes nothing.
        case ended(LiveEnd)
        case off
        /// The camera did not send in time.
        case late
        /// A request did not work.
        case failed
        /// The connection failed, or the phone is on another network.
        case lost
    }

    /// For the camera to start, and then for its first picture.
    private static let patience: Duration = .seconds(30)

    /// The pauses between two requests that ask whether something is there. Most cameras are there soon.
    private struct Pauses {
        private var usual = Duration.milliseconds(500)

        mutating func next() -> Duration {
            defer { usual = min(usual * 2, .seconds(2)) }
            return usual
        }
    }

    /// What the user watches. Nil before the server's offer, and after the end.
    private(set) var connection: (any LiveConnection)?
    private(set) var isLost = false
    /// The server was busy, and wants no request before this time.
    private(set) var busyUntil: ContinuousClock.Instant?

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
        try stopIfCancelled()
        do throws(LiveFailure) {
            return try await kept { () async throws(LiveFailure) in try await api.openRelay(to: camera, tile: tile) }
        } catch {
            // The installation no longer has the camera.
            if case .refused(let refusal) = error, refusal.status == 404 { throw .ended(.failed) }
            throw ending(error)
        }
    }

    private func waitUntilReady(_ relay: Relay, until deadline: ContinuousClock.Instant) async throws(Ending) {
        var (relay, pauses) = (relay, Pauses())
        while true {
            try stopIfCancelled()
            if !relay.hasLiveView { throw .off }
            switch relay.state {
            case .ready: return
            case .closing, .closed, .failed:
                throw relay.failure == "agent_offline" ? .ended(.agentOffline) : .failed
            case .pending: break
            }
            try await pause(pauses.next(), until: deadline)
            do throws(LiveFailure) { relay = try await sessions.api.relay(relay.id) } catch {
                guard error.isPassing else { throw ending(error) }
                noteBusy(error)
            }
        }
    }

    /// Meanwhile the server finds its addresses, one after the other.
    private func waitForPicture(
        _ viewer: Viewer, of relay: String, until deadline: ContinuousClock.Instant
    ) async throws(Ending) {
        var (isComplete, pauses) = (viewer.remote.isComplete, Pauses())
        while !isComplete, !isConnected {
            try await pause(pauses.next(), until: deadline)
            if isConnected { break }
            do throws(LiveFailure) {
                let more = try await sessions.api.remoteCandidates(for: viewer.id, of: relay)
                connection?.addRemoteCandidates(more.candidates)
                isComplete = more.isComplete
            } catch {
                // Without the rest it may connect too.
                noteBusy(error)
            }
        }
        while !hasPicture { try await pause(Self.patience, until: deadline) }
    }

    private func openViewer(of relay: String, until deadline: ContinuousClock.Instant) async throws(Ending) -> Viewer {
        let api = sessions.api
        var pauses = Pauses()
        while true {
            try stopIfCancelled()
            let failure: LiveFailure
            do throws(LiveFailure) {
                return try await kept { () async throws(LiveFailure) in try await api.openViewer(of: relay) }
            } catch { failure = error }
            guard failure.isBusy || failure.isEarly else { throw ending(failure) }
            noteBusy(failure)
            try await pause(pauses.next(), until: deadline)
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
        do throws(LiveFailure) {
            try await kept { () async throws(LiveFailure) in
                try await api.send(answer: answer, to: viewer.id, of: relay)
            }
        } catch { throw ending(error) }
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
    ) async throws(LiveFailure) -> Value {
        try await Task { () async -> Result<Value, LiveFailure> in
            do throws(LiveFailure) { return .success(try await request()) } catch { return .failure(error) }
        }.value.get()
    }

    private func stopIfCancelled() throws(Ending) {
        if Task.isCancelled { throw .lost }
    }

    /// Longer when the server is busy. Throws at the deadline, unless the picture is there by then.
    private func pause(_ pause: Duration, until deadline: ContinuousClock.Instant) async throws(Ending) {
        let time = sessions.time
        let now = time.now()
        let end = min(max(now + pause, busyUntil ?? now), deadline)
        if end > now { do { try await time.sleep(end - now) } catch { throw .lost } }
        if !hasPicture, time.now() >= deadline { throw .late }
    }

    private func noteBusy(_ failure: LiveFailure) {
        if let pause = failure.retryAfter { busyUntil = sessions.time.now() + .seconds(pause) }
    }

    private func ending(_ failure: LiveFailure) -> Ending {
        noteBusy(failure)
        guard case .refused(let refusal) = failure, let end = LiveEnd(refusal) else { return .failed }
        return .ended(end)
    }

    private func untilCancelled() async -> Ending {
        let (never, end) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        withExtendedLifetime(end) {}
        return .lost
    }
}

extension LiveFailure {
    /// The relay says that it is ready a moment before viewers can join it.
    fileprivate var isEarly: Bool {
        guard case .refused(let refusal) = self else { return false }
        return ["relay_session_activating", "relay_session_not_found"].contains(refusal.error)
    }
}

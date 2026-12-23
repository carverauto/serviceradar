import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// Live view on one phone, with a clock that the test moves.
@MainActor final class LiveLife {
    let server = FakeCameraServer()
    let clock = ManualClock()
    let media = FakeMedia()
    let sessions: LiveSessions

    init(
        allowed: @escaping @MainActor () async -> Void = {}, random: @escaping @Sendable () -> Double = { 0 }
    ) throws {
        let api = CamerasAPI(client: try signedInClient(server), address: host01)
        sessions = LiveSessions(
            api: api, media: media.media, time: clock.screenTime, allowed: allowed, random: random)
    }

    func camera(_ id: String = "camera-1") -> LiveCamera { LiveCamera(id, sessions: sessions) }

    /// A camera with an answered offer.
    func connected(_ id: String = "camera-1") async throws -> LiveCamera {
        let camera = camera(id)
        camera.start()
        try await until { answers == 1 }
        return camera
    }

    /// How many connections the server has an answer for.
    var answers: Int { server.sent.count { $0.hasSuffix("/answer") } }

    /// Waits for something that happens without the clock.
    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<50_000 where !condition() { try await Task.sleep(for: .microseconds(100)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    /// Lets the app do more than a request needs to reach the server, for one that must not come.
    func settle() async { for _ in 0..<200 { await Task.yield() } }

    /// Moves the clock while the app waits for it, from one time that somebody waits for to the next.
    func pass(_ duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let end = clock.now + duration
        while true {
            try await until({ clock.nextEnd != nil }, sourceLocation: sourceLocation)
            guard let next = clock.nextEnd, next <= end else { break }
            clock.move(to: next)
        }
        clock.move(to: end)
    }

    /// Moves the clock as `pass` does, until something has happened. With several cameras it must not run ahead
    /// of the work of the others.
    func pass(
        atMost duration: Duration, isShared: Bool = false, until condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let end = clock.now + duration
        while !condition() {
            if isShared { await settle() }
            try await until({ condition() || clock.nextEnd != nil }, sourceLocation: sourceLocation)
            guard !condition(), let next = clock.nextEnd else { return }
            try #require(next <= end, sourceLocation: sourceLocation)
            clock.move(to: next)
        }
    }
}

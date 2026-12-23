import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// How a picture that was lost comes back. The shared scenarios have the usual ways, with pauses of exact length.
@MainActor @Suite struct LiveReconnectTests {
    /// Loses the picture and returns the times of the next requests to open the camera, in milliseconds.
    private func tries(_ count: Int, _ random: Double, _ answer: Result<HTTPResponse, TransportError>) async throws
        -> [Int]
    {
        let life = try LiveLife(random: { random })
        let camera = try await life.connected()
        life.media.connections[0].happen(.firstFrame)
        let start = life.clock.now
        life.server.instead = { $0 == FakeCameraServer.opening ? answer : nil }
        life.media.connections[0].happen(.failed)
        func openings() -> Int { life.server.sent.count { $0 == FakeCameraServer.opening } }
        var times: [Int] = []
        for number in 1...count {
            try await life.pass(atMost: .seconds(100)) { openings() == number + 1 }
            times.append(Int(((life.clock.now - start) / .milliseconds(1)).rounded()))
        }
        camera.stop()
        await life.sessions.ended()
        return times
    }

    @Test(arguments: [
        (-1.0, [700, 2100, 4900, 10_500, 21_700, 42_700, 63_700]),
        (1.0, [1300, 3900, 9100, 19_500, 40_300, 79_300, 118_300]),
    ])
    func thePausesAreSpread(random: Double, times: [Int]) async throws {
        #expect(try await tries(times.count, random, .failure(.offline)) == times)
    }

    @Test func aBusyServerIsNeverAskedEarly() async throws {
        let busy = HTTPResponse.json(429, "{}", headers: ["Retry-After": "2"])
        #expect(try await tries(3, -1, .success(busy)) == [700, 3300, 6100])
    }

    @Test func aBusyServerIsLeftAloneAlsoWhenItsRelayIsGivenUp() async throws {
        let life = try LiveLife()
        let camera = try await life.connected()
        life.server.questionsUntilReady = 100
        life.server.instead = {
            $0.hasPrefix("GET") ? .success(.json(503, "{}", headers: ["Retry-After": "60"])) : nil
        }
        life.media.connections[0].happen(.failed)
        // The second relay opens after a second, and the first question about it is half a second later.
        try await life.pass(atMost: .seconds(100)) { life.server.relays.count == 3 }
        #expect(life.clock.now == .milliseconds(61_500))
        camera.stop()
        await life.sessions.ended()
    }

    @Test func everyPhoneHasPausesOfItsOwn() throws {
        let api = CamerasAPI(client: try signedInClient(FakeCameraServer()), address: host01)
        let sessions = LiveSessions(api: api, media: FakeMedia().media)
        let pauses = (0..<1000).map { _ in sessions.spread(.seconds(10)) }
        #expect(pauses.allSatisfy { $0 >= .seconds(7) && $0 <= .seconds(13) })
        #expect(pauses.contains { $0 < .seconds(8) } && pauses.contains { $0 > .seconds(12) })
    }

    @Test func aTapCountsWhileTheOldSessionIsStillBeingClosed() async throws {
        let life = try LiveLife()
        let camera = try await life.connected()
        life.server.isHolding = true
        life.media.connections[0].happen(.failed)
        #expect(camera.state == .reconnecting && camera.canRetry)
        try await life.until { life.server.unanswered == 1 }
        camera.retry()
        #expect(camera.state == .reconnecting && !camera.canRetry)
        life.server.letGo()
        try await life.until { life.answers == 2 }
        #expect(life.clock.now == .zero && life.server.violations == [])
    }

    @Test func aUserWhoLeavesDuringThePauseIsNotBroughtBack() async throws {
        let life = try LiveLife()
        let camera = try await life.connected()
        life.media.connections[0].happen(.failed)
        try await life.until { life.clock.nextEnd == .seconds(1) }
        camera.stop()
        await life.sessions.ended()
        #expect(camera.state == .connecting && !camera.canRetry && life.clock.nextEnd == nil)
        camera.networkChanged()
        camera.retry()
        #expect(camera.state == .connecting && life.server.relays.count == 1)
    }

    @Test func noSessionBeginsBeforeItIsAllowed() async throws {
        let (lock, unlock) = AsyncStream<Void>.makeStream()
        var isWaiting = false
        let life = try LiveLife(allowed: {
            isWaiting = true
            for await _ in lock {}
        })
        let camera = life.camera()
        camera.start()
        try await life.until { isWaiting }
        await life.settle()
        #expect(life.server.sent == [] && camera.state == .connecting)
        unlock.finish()
        try await life.until { life.answers == 1 }
    }

    @Test func aUserCanLeaveWhileNoSessionMayBegin() async throws {
        var unlock: CheckedContinuation<Void, Never>?
        let life = try LiveLife(allowed: { await withCheckedContinuation { unlock = $0 } })
        let camera = life.camera()
        camera.start()
        try await life.until { unlock != nil }
        camera.networkChanged()
        #expect(camera.state == .connecting)
        camera.stop()
        var hasEnded = false
        Task {
            await life.sessions.ended()
            hasEnded = true
        }
        try await life.until { hasEnded }
        #expect(life.server.sent == [])
        unlock?.resume()
    }
}

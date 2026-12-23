import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// What the shared scenarios do not reach.
@MainActor @Suite struct LiveCameraTests {
    private let life: LiveLife
    private var server: FakeCameraServer { life.server }

    init() throws { life = try LiveLife() }

    @Test func aRequestThatFailsIsTriedAgainOnlyAfterAConnection() async throws {
        server.instead = { $0.hasSuffix("/webrtc/session") ? .failure(.failed) : nil }
        let camera = life.camera()
        camera.start()
        try await life.until { camera.state == .ended(.failed) }
        server.instead = { _ in nil }
        camera.retry()
        try await life.until { life.answers == 1 }
        life.media.connections[0].happen(.failed)
        server.instead = { _ in .failure(.failed) }
        try await life.pass(.seconds(6))
        #expect(camera.state == .reconnecting)
        try await life.pass(atMost: .seconds(2)) { camera.state == .ended(.lost) }
    }

    @Test func theTriesCountAgainAfterASteadyPicture() async throws {
        let camera = try await life.connected()
        for tries in 1...3 {
            // The picture is there for a moment only.
            life.media.connections.last?.happen(.firstFrame)
            life.media.connections.last?.happen(.failed)
            try await life.pass(atMost: .seconds(4)) { life.answers == tries + 1 }
        }
        life.media.connections.last?.happen(.firstFrame)
        life.clock.move(to: life.clock.now + .seconds(30))
        life.media.connections.last?.happen(.failed)
        #expect(camera.state == .reconnecting)
        try await life.pass(atMost: .seconds(1)) { life.answers == 5 }
    }

    @Test func aMeteredNetworkGetsASmallPictureOfTheSameShape() async throws {
        life.sessions.isMetered = true
        let sizes = [((320, 180), (320, 180)), ((1920, 1080), (640, 360)), ((720, 1080), (240, 360))]
        for (index, (size, expected)) in sizes.enumerated() {
            let camera = life.camera("camera-\(index)")
            camera.tile = PixelSize(width: size.0, height: size.1)
            camera.start()
            try await life.until { life.media.connections.count == index + 1 }
            let tile: JSONValue = .object(["width": .integer(Int64(expected.0)), "height": .integer(Int64(expected.1))])
            #expect(server.bodies.contains(.object(["camera_source_id": .string("camera-\(index)"), "tile": tile])))
            camera.stop()
        }
    }

    @Test func aConnectionWithoutAPictureEnds() async throws {
        let camera = try await life.connected()
        life.media.connections[0].happen(.connected)
        try await life.pass(.seconds(29))
        #expect(camera.state == .connecting)
        try await life.pass(atMost: .seconds(2)) { camera.state == .ended(.late) }
        try await life.until { server.open == 0 }
    }

    @Test(arguments: [
        (#"{"error":"camera_retired","message":"camera was retired"}"#, LiveEnd.refused("camera was retired")),
        (#"{"error":"agent_offline","message":"assigned agent is offline"}"#, .agentOffline),
        // The user opened the last one on another device in the same moment.
        (#"{"error":"live_budget_exhausted"}"#, .full),
        (#"{"error":"relay_session_unavailable"}"#, .failed),
    ])
    func saysWhyTheServerRefuses(answer: String, end: LiveEnd) async throws {
        server.instead = { $0 == FakeCameraServer.opening ? .success(.json(409, answer)) : nil }
        let camera = life.camera()
        camera.start()
        try await life.until { camera.state == .ended(end) }
    }

    @Test func aRelayThatFailsSaysWhyAndIsClosed() async throws {
        server.questionsUntilReady = 100
        let failed = #"{"data":{"id":"relay-0","playback_state":"failed","failure_reason":"agent_offline"}}"#
        server.instead = { $0 == "GET /api/camera-relay-sessions/relay-0" ? .success(.json(200, failed)) : nil }
        let camera = life.camera()
        camera.start()
        try await life.pass(atMost: .seconds(1)) { camera.state == .ended(.agentOffline) }
        try await life.until { server.open == 0 }
    }

    @Test func aLostQuestionDoesNotEndTheWait() async throws {
        server.questionsUntilReady = 3
        var losses: [Result<HTTPResponse, TransportError>] = [.failure(.offline), .success(.json(503, ""))]
        server.instead = { $0.hasPrefix("GET /api/camera-relay") && !losses.isEmpty ? losses.removeFirst() : nil }
        let camera = life.camera()
        camera.start()
        try await life.pass(atMost: .seconds(5)) { life.answers == 1 }
        #expect(losses.isEmpty)
        #expect(camera.state == .connecting)
    }

    @Test func aPhoneThatCannotShowVideoClosesTheSession() async throws {
        life.media.isBroken = true
        let camera = life.camera()
        camera.start()
        try await life.until { camera.state == .ended(.failed) && server.open == 0 }
        #expect(server.violations == [])
    }

    @Test func aCameraCountsUntilTheServerHasClosedIt() async throws {
        let cameras = (1...5).map { life.camera("camera-\($0)") }
        for camera in cameras.prefix(4) { camera.start() }
        try await life.until { life.answers == 4 }
        server.isHolding = true
        cameras[0].stop()
        try await life.until { server.sent.last?.hasPrefix("DELETE") == true }
        cameras[4].start()
        try await life.until { cameras[4].state == .ended(.full) }
        server.letGo()
        try await life.until {
            cameras[4].retry()
            return life.answers == 5
        }
        #expect(server.violations == [])
    }

    @Test func manyCandidatesGoInSeveralRequests() async throws {
        life.media.candidates = 70
        let camera = life.camera()
        camera.start()
        try await life.until { server.sent.count { $0.hasSuffix("/candidates") } == 3 }
        let sizes = server.bodies.compactMap { body -> Int? in
            guard case .object(let fields) = body, case .array(let list)? = fields["candidates"] else { return nil }
            return list.count
        }
        #expect(sizes == [32, 32, 6])
    }

    @Test func aPictureEndsTheQuestionsForMoreCandidates() async throws {
        server.instead = {
            $0.hasPrefix("GET") && $0.contains("webrtc")
                ? .success(.json(200, #"{"data":{"ice_gathering_state":"gathering"}}"#)) : nil
        }
        _ = try await life.connected()
        try await life.pass(.seconds(2))
        life.media.connections[0].happen(.firstFrame)
        let before = server.sent
        #expect(before.count { $0.hasPrefix("GET") && $0.contains("webrtc") } == 4)
        life.clock.move(to: life.clock.now + .seconds(60))
        // Long enough for a request that must not come.
        try await Task.sleep(for: .milliseconds(20))
        #expect(server.sent == before)
    }

    @Test func signingOutDoesNotWaitForAServerThatIsGone() async throws {
        let camera = try await life.connected()
        server.isHolding = true
        camera.stop()
        let signingOut = Task { await life.sessions.endedSoon() }
        try await life.until { life.clock.nextEnd == .seconds(5) }
        life.clock.move(to: .seconds(5))
        await signingOut.value
        #expect(server.unanswered == 1)
        server.letGo()
        await life.sessions.ended()
    }
}

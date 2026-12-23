import PropertyBased
import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// A user who goes from camera to camera on a network that is slow and changes.
@MainActor @Suite struct LiveCameraPropertyTests {
    enum Step: Sendable {
        case wait(milliseconds: Int)
        /// The user sees these cameras from now on. They can be more than a phone may open.
        case see(Range<Int>)
        case retry(Int)
        /// Something happens to one of the connections, or to an old one.
        case report(Int, LiveEvent)
        case changeNetwork
        case suspend
        case resume
        /// The answers of the server are on their way until they arrive.
        case holdAnswers
        case answersArrive
        case answerArrives(Int)
        /// What the server says to those that open a camera from now on.
        case answerOpening(Opening)
    }

    enum Opening: Sendable { case yes, no, busy, lost }

    nonisolated static let cameras = 6

    // Repeated entries are more likely.
    nonisolated static let steps: [Step] =
        [
            .wait(milliseconds: 500), .wait(milliseconds: 500), .wait(milliseconds: 4000), .wait(milliseconds: 40_000),
            .see(0..<0), .see(0..<1), .see(0..<4), .see(0..<6), .see(2..<4), .see(2..<6), .changeNetwork, .suspend,
            .resume, .resume, .holdAnswers, .holdAnswers, .answersArrive, .retry(0), .retry(5),
            .answerOpening(.yes), .answerOpening(.yes), .answerOpening(.no), .answerOpening(.busy),
            .answerOpening(.lost),
        ]
        + (0..<4).flatMap {
            [
                Step.report($0, .firstFrame), .report($0, .firstFrame), .report($0, .failed), .answerArrives($0),
                .answerArrives($0), .answerArrives($0),
            ]
        }

    /// The newest connection breaks after its first picture, and the server opens no other one.
    nonisolated static let loss: [Step] = [
        .answersArrive, .report(0, .firstFrame), .answerOpening(.no), .report(0, .failed), .wait(milliseconds: 4000),
    ]

    @Test func staysWithinTheLimitsAndClosesEverythingOnce() async {
        var reached: Set<String> = []
        let step = Gen<[Step]?>.element(of: Self.steps.map { [$0] } + [Self.loss, Self.loss]).map { $0 ?? [] }
        await propertyCheck(count: 60, input: step.array(of: 10...60), Gen.int(in: -10...10)) { steps, spread in
            let life = try LiveLife(random: { Double(spread) / 10 })
            let cameras = (0..<Self.cameras).map { life.camera("camera-\($0)") }
            var seen = 0..<0
            for step in steps.joined() {
                if case .see(let cameras) = step { seen = cameras }
                take(step, cameras, life)
                // The user does not wait for the app, so some work is still under way.
                for _ in 0..<15 { await Task.yield() }
                reached.formUnion(cameras.map(\.state.title))
                if life.server.open == FakeCameraServer.most { reached.insert("most") }
            }
            if life.server.unanswered > 0 { reached.insert("late") }
            if cameras.contains(where: { $0.state == .reconnecting }) { reached.insert("comes back") }
            try await everyCameraOpens(seen, cameras, life)
            for camera in cameras { camera.stop() }
            await life.sessions.ended()
            #expect(life.server.violations == [])
            #expect(life.server.open == 0)
            #expect(life.server.relays.allSatisfy { !$0.viewers.contains(true) })
            #expect(life.media.connections.allSatisfy { $0.closes == 1 })
        }
        // The runs must reach the cases this test is about.
        #expect(
            reached.isSuperset(of: [
                "Connecting", "Live", "Reconnecting", "Ended", "Not opened", "most", "late", "comes back",
            ]))
    }

    /// Whatever happened before, a camera that the user watches is opened when the server and the network work again.
    private func everyCameraOpens(_ seen: Range<Int>, _ cameras: [LiveCamera], _ life: LiveLife) async throws {
        life.server.letGo()
        life.server.instead = { _ in nil }
        for camera in cameras { camera.resume() }
        // The longest pause is 39 seconds, and a camera without a picture keeps its room for 30.
        try await life.pass(atMost: .seconds(120), isShared: true) {
            let open = life.server.relays.filter { $0.isOpen && $0.viewers.contains(true) }.map(\.camera)
            return open.count == FakeCameraServer.most
                || seen.allSatisfy {
                    open.contains("camera-\($0)") || ![.connecting, .reconnecting].contains(cameras[$0].state)
                }
        }
    }

    private func take(_ step: Step, _ cameras: [LiveCamera], _ life: LiveLife) {
        switch step {
        case .wait(let milliseconds): life.clock.move(to: life.clock.now + .milliseconds(milliseconds))
        case .see(let seen):
            for (index, camera) in cameras.enumerated() {
                if seen.contains(index) { camera.start() } else { camera.stop() }
            }
        case .retry(let index): cameras[index].retry()
        case .report(let back, let event):
            let connections = life.media.connections
            if back < connections.count { connections[connections.count - 1 - back].happen(event) }
        case .changeNetwork:
            life.sessions.isMetered.toggle()
            for camera in cameras { camera.networkChanged() }
        case .suspend: for camera in cameras { camera.suspend() }
        case .resume: for camera in cameras { camera.resume() }
        case .holdAnswers: life.server.isHolding = true
        case .answersArrive: life.server.letGo()
        case .answerArrives(let index): life.server.letGo(index)
        case .answerOpening(let opening):
            let answer: Result<HTTPResponse, TransportError>? =
                switch opening {
                case .yes: nil
                case .no: .success(.json(403, "{}"))
                case .busy: .success(.json(503, "{}", headers: ["Retry-After": "25"]))
                case .lost: .failure(.offline)
                }
            life.server.instead = { $0 == FakeCameraServer.opening ? answer : nil }
        }
    }
}

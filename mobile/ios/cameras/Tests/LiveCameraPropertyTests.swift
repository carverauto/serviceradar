import PropertyBased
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
    }

    nonisolated static let cameras = 6

    // Repeated entries are more likely.
    nonisolated static let steps: [Step] =
        [
            .wait(milliseconds: 500), .wait(milliseconds: 500), .wait(milliseconds: 4000), .wait(milliseconds: 40_000),
            .see(0..<0), .see(0..<1), .see(0..<4), .see(0..<6), .see(2..<4), .see(2..<6), .changeNetwork, .suspend,
            .resume, .resume, .holdAnswers, .holdAnswers, .answersArrive, .retry(0), .retry(5),
        ]
        + (0..<4).flatMap {
            [
                Step.report($0, .firstFrame), .report($0, .firstFrame), .report($0, .failed), .answerArrives($0),
                .answerArrives($0), .answerArrives($0),
            ]
        }

    @Test func staysWithinTheLimitsAndClosesEverythingOnce() async {
        var reached: Set<String> = []
        let step = Gen<Step?>.element(of: Self.steps).map { $0 ?? .resume }
        await propertyCheck(count: 60, input: step.array(of: 10...60), Gen.int(in: 0...8)) { steps, limit in
            let life = try LiveLife()
            // Some servers have no budget.
            life.server.limit = limit > 6 ? nil : limit
            let cameras = (0..<Self.cameras).map { life.camera("camera-\($0)") }
            for step in steps {
                take(step, cameras, life)
                // The user does not wait for the app, so some work is still under way.
                for _ in 0..<15 { await Task.yield() }
                reached.formUnion(cameras.map(\.state.title))
                if life.server.open == FakeCameraServer.most { reached.insert("most") }
            }
            if life.server.unanswered > 0 { reached.insert("late") }
            for camera in cameras { camera.stop() }
            life.server.letGo()
            await life.sessions.ended()
            #expect(life.server.violations == [])
            #expect(life.server.open == 0)
            #expect(life.server.relays.allSatisfy { !$0.viewers.contains(true) })
            #expect(life.media.connections.allSatisfy { $0.closes == 1 })
        }
        // The runs must reach the cases this test is about.
        #expect(reached.isSuperset(of: ["Connecting", "Live", "Reconnecting", "Ended", "most", "late"]))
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
        }
    }
}

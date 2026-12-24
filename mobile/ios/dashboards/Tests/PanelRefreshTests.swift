import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Synchronization
import Testing

/// Panels that load again by themselves, on a clock the test moves.
@MainActor @Suite struct PanelRefreshTests {
    private let transport = AnsweringTransport()
    private let time = HandClock()

    /// One panel for each interval in seconds. The panel's ID is its place.
    private func open(_ intervals: [Int]) throws -> OpenDashboard {
        let panels = intervals.enumerated().map { index, seconds in
            #"{"id":"\#(index)","title":"","type":"stat","layout":{},"refresh_seconds":\#(seconds)}"#
        }
        let document = """
            {"id":"d","title":"","description":null,"favorite":false,"template":false,"web_path":"/dashboard/d",
             "folder":null,"variables":[],"panels":[\(panels.joined(separator: ","))]}
            """
        return OpenDashboard(
            try Dashboard(document: Data(document.utf8)), api: DashboardsAPI(client: try signedInClient(transport)),
            time: time.screenTime)
    }

    @Test func loadsEachPanelAtItsOwnInterval() async throws {
        let dashboard = try open([10, 25, 0])
        let screen = Task { await dashboard.keepFresh() }
        try await time.untilAsleep()
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == ["0", "1", "2"])

        for (seconds, loads) in [(10, ["0"]), (10, ["0"]), (5, ["1"]), (5, ["0"])] {
            try await time.pass(.seconds(seconds))
            await dashboard.finishLoading()
            #expect(await transport.takeLoads() == loads)
        }

        // Nothing is loaded while the dashboard is not on the screen. What is due then comes at once.
        screen.cancel()
        await screen.value
        time.jump(.seconds(100))
        #expect(await transport.takeLoads() == [])
        let back = Task { await dashboard.keepFresh() }
        try await time.untilAsleep()
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == ["0", "1"])
        back.cancel()
        await back.value
    }

    @Test func waitsAsLongAsTheServerAsked() async throws {
        let dashboard = try open([10])
        await transport.fail(with: HTTPResponse(status: 503, headers: ["Retry-After": "30"]))
        await dashboard.reload()
        _ = await transport.takeLoads()
        await transport.fail(with: nil)

        let screen = Task { await dashboard.keepFresh() }
        try await time.pass(.seconds(29))
        #expect(await transport.takeLoads() == [])
        try await time.pass(.seconds(1))
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == ["0"])
        #expect(dashboard.states["0"]?.failure == nil)
        screen.cancel()
        await screen.value
    }

    /// The pause starts when the answer arrives, however long it took.
    @Test func waitsFromTheAnswerOfASlowServer() async throws {
        let dashboard = try open([10])
        await transport.fail(with: HTTPResponse(status: 503, headers: ["Retry-After": "30"]))
        await transport.answer(after: .seconds(20), on: time)
        await dashboard.reload()
        _ = await transport.takeLoads()
        await transport.fail(with: nil)
        await transport.answer(after: .zero, on: time)

        let screen = Task { await dashboard.keepFresh() }
        try await time.pass(.seconds(29))
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == [])
        try await time.pass(.seconds(1))
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == ["0"])
        screen.cancel()
        await screen.value
    }

    /// Without this the task would wake up again and again for nothing.
    @Test func endsWhenNoPanelRefreshes() async throws {
        let dashboard = try open([0, 0])
        await dashboard.keepFresh()
        await dashboard.finishLoading()
        #expect(await transport.takeLoads() == ["0", "1"])
    }
}

extension OpenDashboard {
    fileprivate func finishLoading() async {
        for panel in dashboard.panels where states[panel.id]?.isLoading == true { await reload(panel) }
    }
}

private actor AnsweringTransport: HTTPTransport {
    private var loads: [String] = []
    private var failure: HTTPResponse?
    private var slowness: (clock: HandClock, duration: Duration)?

    func fail(with response: HTTPResponse?) { failure = response }

    /// Each answer takes `duration` on `clock`.
    func answer(after duration: Duration, on clock: HandClock) { slowness = (clock, duration) }

    /// The panels that were asked for since the last call.
    func takeLoads() -> [String] {
        defer { loads = [] }
        return loads.sorted()
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        let id = request.url.pathComponents.suffix(2).first ?? ""
        loads.append(id)
        if let slowness { slowness.clock.jump(slowness.duration) }
        let body =
            #"{"panel_id":"\#(id)","type":"stat","generated_at":"2027-01-02T00:00:00Z","data":null,"error":null}"#
        return failure ?? HTTPResponse(status: 200, body: Data(body.utf8))
    }
}

/// Moves only when the test says so. One task at a time can sleep on it.
private final class HandClock: Sendable {
    private struct State {
        var now = ContinuousClock.now
        var end: ContinuousClock.Instant?
        var sleeper: CheckedContinuation<Void, any Error>?
    }
    private let state = Mutex(State())

    var screenTime: ScreenTime {
        ScreenTime(now: { self.state.withLock { $0.now } }, sleep: { try await self.sleep($0) })
    }

    private func sleep(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sleeper in
                state.withLock {
                    $0.end = $0.now + duration
                    $0.sleeper = sleeper
                }
                if Task.isCancelled { wake(CancellationError()) }
            }
        } onCancel: {
            wake(CancellationError())
        }
    }

    private func wake(_ error: (any Error)?) {
        let sleeper = state.withLock {
            defer { $0.sleeper = nil }
            return $0.sleeper
        }
        if let error { sleeper?.resume(throwing: error) } else { sleeper?.resume() }
    }

    func untilAsleep() async throws {
        for _ in 0..<100_000 where state.withLock({ $0.sleeper == nil }) { await Task.yield() }
        try #require(state.withLock { $0.sleeper != nil })
    }

    func jump(_ duration: Duration) { state.withLock { $0.now += duration } }

    /// Waits until the task sleeps, moves the time, and wakes the task when its time has come.
    func pass(_ duration: Duration) async throws {
        try await untilAsleep()
        jump(duration)
        if state.withLock({ state in state.end.map { $0 <= state.now } ?? false }) {
            wake(nil)
            try await untilAsleep()
        }
    }
}

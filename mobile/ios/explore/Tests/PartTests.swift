import ServiceRadarCore
import ServiceRadarDashboards
import Synchronization
import Testing

@testable import ServiceRadarExplore

@MainActor @Suite struct PartTests {
    private final class Clock: Sendable {
        private let time = Mutex(ContinuousClock.now)
        func advance(_ duration: Duration) { time.withLock { $0 += duration } }
        var screenTime: ScreenTime { ScreenTime(now: { self.time.withLock { $0 } }, sleep: { _ in }) }
    }

    /// A server that answers when the test says so.
    @MainActor private final class Server {
        var waiting: [CheckedContinuation<Result<Int?, APIError>, Never>] = []
        var requests = 0

        func ask() async throws(APIError) -> Int? {
            requests += 1
            return try await withCheckedContinuation { waiting.append($0) }.get()
        }

        func answer(_ result: Result<Int?, APIError>) async {
            for _ in 0..<1000 where waiting.isEmpty { await Task.yield() }
            waiting.removeFirst().resume(returning: result)
            for _ in 0..<20 { await Task.yield() }
        }
    }

    private let clock = Clock()
    private let server = Server()

    private func part() -> Part<Int> {
        let server = server
        return Part(time: clock.screenTime) { () async throws(APIError) in try await server.ask() }
    }

    @Test func loadsOnlyWhenItIsSeenAndAgainAfterAMinute() async {
        let part = part()
        part.refreshIfDue()
        await part.refresh()
        #expect(server.requests == 0)
        part.show()
        part.show()
        await server.answer(.success(1))
        #expect(part.state == .shown(1) && server.requests == 1)
        clock.advance(.seconds(59))
        part.refreshIfDue()
        clock.advance(.seconds(1))
        part.refreshIfDue()
        part.refreshIfDue()
        await server.answer(.success(nil))
        #expect(part.state == .empty && server.requests == 2)
    }

    @Test func aFailureKeepsWhatIsThereUnlessItIsGone() async {
        let part = part()
        part.show()
        await server.answer(.success(1))
        part.retry()
        await server.answer(.failure(.serverUnavailable(retryAfter: 90)))
        #expect(part.state == .shown(1, failure: .serverUnavailable(retryAfter: 90)))
        // The server asked for this pause.
        clock.advance(.seconds(89))
        part.refreshIfDue()
        clock.advance(.seconds(1))
        part.refreshIfDue()
        await server.answer(.failure(.notFound))
        #expect(part.state == .failed(.notFound) && server.requests == 3)
        part.retry()
        #expect(part.state == .loading)
        await server.answer(.failure(.rejected(reason: "starrocks_required")))
        #expect(part.state == .failed(.rejected(reason: "starrocks_required")))
    }

    /// An answer that was on its way is older than what replaced it.
    @Test func anOlderAnswerDoesNotReplaceANewerValue() async {
        let part = part()
        part.show()
        for _ in 0..<1000 where server.waiting.isEmpty { await Task.yield() }
        part.replace(7)
        await server.answer(.success(1))
        #expect(part.state == .shown(7))

        // The answer to an earlier question.
        part.retry()
        for _ in 0..<1000 where server.waiting.isEmpty { await Task.yield() }
        let server = server
        part.restart { () async throws(APIError) in (try await server.ask()).map { $0 * 10 } }
        #expect(part.state == .loading)
        await server.answer(.success(2))
        #expect(part.state == .loading)
        await server.answer(.success(3))
        #expect(part.state == .shown(30))
    }
}

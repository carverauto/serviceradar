import Foundation
import ServiceRadarCore
import Testing

/// One signed-in installation with a fake server and a clock the test moves.
struct SignedInFixture {
    let clock = TestClock()
    let store = MemoryStore()
    let server: FakeServer
    let session: Session
    let client: APIClient

    init() async throws {
        server = FakeServer(clock: clock, store: store)
        try await server.signIn()
        session = Session(
            endpoints: try oauthEndpoints(), transport: server, store: store, now: { [clock] in clock.now })
        client = APIClient(address: host01, transport: server, session: session)
    }

    func expireAccessToken() { clock.advance(FakeServer.accessLifetime + 1) }

    /// Starts something and waits until its request of this kind is on the way and held.
    func hold<Value: Sendable>(
        _ kind: FakeServer.Kind, of work: @escaping @Sendable () async throws -> Value
    ) async throws -> Task<Value, any Error> {
        await server.pause(kind)
        let task = Task { try await work() }
        for _ in 0..<100_000 where await !server.isHolding(kind) { await Task.yield() }
        try #require(await server.isHolding(kind))
        return task
    }
}

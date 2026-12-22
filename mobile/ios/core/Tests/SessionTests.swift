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

    func waitForPausedRefresh() async throws {
        for _ in 0..<100_000 where await !server.hasPausedRefresh { await Task.yield() }
        try #require(await server.hasPausedRefresh)
    }
}

@Suite struct SessionTests {
    @Test func concurrentCallersShareOneRefresh() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { _ = try await app.client.bootstrap() } }
            try await group.waitForAll()
        }
        #expect(await app.server.refreshRequests == 1)
        #expect(await app.server.apiRequests == 20)
    }

    @Test func aCancelledCallerDoesNotStopTheRefresh() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.pauseRefresh()
        let first = Task { try await app.client.bootstrap() }
        try await app.waitForPausedRefresh()
        let second = Task { try await app.client.bootstrap() }
        first.cancel()
        await app.server.resumeRefresh()
        _ = try await second.value
        #expect(await app.server.refreshRequests == 1)
    }

    @Test func refreshesShortlyBeforeExpiry() async throws {
        let app = try await SignedInFixture()
        app.clock.advance(FakeServer.accessLifetime - 61)
        _ = try await app.client.bootstrap()
        #expect(await app.server.refreshRequests == 0)
        app.clock.advance(31)
        _ = try await app.client.bootstrap()
        #expect(await app.server.refreshRequests == 1)
    }

    @Test func aFailedEarlyRefreshDoesNotFailTheRequest() async throws {
        let app = try await SignedInFixture()
        app.clock.advance(FakeServer.accessLifetime - 30)
        await app.server.inject(.unavailable)
        _ = try await app.client.bootstrap()
        #expect(app.store.tokens?.accessToken == "access-1")
    }

    @Test(arguments: [
        (FakeServer.Fault.offline, APIError.offline),
        (.responseLost, .offline),
        (.slowDown, .serverUnavailable(retryAfter: 7)),
        (.unavailable, .serverUnavailable(retryAfter: nil)),
    ])
    func aTemporaryFailureKeepsTheSession(fault: FakeServer.Fault, error: APIError) async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.inject(fault)
        await #expect(throws: error) { try await app.client.bootstrap() }
        #expect(app.store.tokens?.refreshToken == "refresh-1")
        _ = try await app.client.bootstrap()
    }

    @Test func aRevokedGrantEndsTheSession() async throws {
        let app = try await SignedInFixture()
        await app.server.revokeGrant()
        await #expect(throws: APIError.sessionEnded) { try await app.client.bootstrap() }
        #expect(app.store.tokens == nil)
        #expect(try await !app.session.isSignedIn())
    }

    @Test func anExpiredSessionWithoutARefreshTokenEnds() async throws {
        let app = try await SignedInFixture()
        let tokens = try #require(app.store.tokens)
        try app.store.save(
            TokenPair(accessToken: tokens.accessToken, refreshToken: nil, expiresAt: tokens.expiresAt))
        app.clock.advance(FakeServer.accessLifetime - 1)
        _ = try await app.client.bootstrap()
        app.clock.advance(1)
        await #expect(throws: APIError.sessionEnded) { try await app.client.bootstrap() }
        #expect(app.store.tokens == nil)
    }

    @Test func aNewPairWaitsUntilItIsStored() async throws {
        let app = try await SignedInFixture()
        _ = try await app.client.bootstrap()
        app.expireAccessToken()
        app.store.setAvailable(false)
        await #expect(throws: APIError.storageUnavailable) { try await app.client.bootstrap() }
        await #expect(throws: APIError.storageUnavailable) { try await app.client.bootstrap() }

        // Too late for the server to take the first refresh token again.
        app.clock.advance(120)
        app.store.setAvailable(true)
        _ = try await app.client.bootstrap()
        #expect(await app.server.refreshRequests == 1)
        #expect(await app.server.violations == [])
    }

    @Test func unreadableStorageIsNotASignOut() async throws {
        let app = try await SignedInFixture()
        app.store.setAvailable(false)
        await #expect(throws: APIError.storageUnavailable) { try await app.session.isSignedIn() }
        app.store.setAvailable(true)
        #expect(try await app.session.isSignedIn())
    }

    @Test func signOutRevokesTheGrant() async throws {
        let app = try await SignedInFixture()
        try await app.session.signOut()
        #expect(app.store.tokens == nil)
        #expect(await app.server.isRevoked)
        await #expect(throws: APIError.sessionEnded) { try await app.client.bootstrap() }
    }

    @Test func signOutClearsTheTokensWhileOffline() async throws {
        let app = try await SignedInFixture()
        await app.server.inject(.offline)
        try await app.session.signOut()
        #expect(app.store.tokens == nil)
        #expect(await !app.server.isRevoked)
    }

    @Test func signOutReportsTokensItCouldNotClear() async throws {
        let app = try await SignedInFixture()
        _ = try await app.client.bootstrap()
        app.store.setAvailable(false)
        await #expect(throws: APIError.storageUnavailable) { try await app.session.signOut() }
        #expect(await app.server.isRevoked)
        app.store.setAvailable(true)
        try await app.session.signOut()
        #expect(app.store.tokens == nil)
    }

    @Test func aRefreshThatFinishesAfterSignOutIsIgnored() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.pauseRefresh()
        let request = Task { try await app.client.bootstrap() }
        try await app.waitForPausedRefresh()
        // Offline, so the server still answers the refresh with a new pair.
        await app.server.inject(.offline)
        try await app.session.signOut()
        await app.server.resumeRefresh()

        await #expect(throws: APIError.sessionEnded) { try await request.value }
        #expect(app.store.tokens == nil)
        #expect(try await !app.session.isSignedIn())
    }

    @Test(arguments: [
        StubTransport(400, body: Data(#"{"error":"invalid_request"}"#.utf8)),
        StubTransport(401, body: Data(#"{"error":"invalid_grant"}"#.utf8)),
        StubTransport(200, body: Data("<html>Sign in to the guest network</html>".utf8)),
        StubTransport(
            200, body: Data(#"{"access_token":"a\r\nX-Added: 1","token_type":"Bearer","expires_in":60}"#.utf8)),
    ])
    func anUnexpectedRefreshAnswerKeepsTheSession(transport: StubTransport) async throws {
        let clock = TestClock()
        let store = MemoryStore()
        let tokens = TokenPair(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: clock.now)
        try store.save(tokens)
        let session = Session(endpoints: try oauthEndpoints(), transport: transport, store: store, now: { clock.now })
        let client = APIClient(address: host01, transport: transport, session: session)
        await #expect {
            try await client.bootstrap()
        } throws: { error in
            if case .unexpected? = error as? APIError { true } else { false }
        }
        #expect(store.tokens == tokens)
    }
}

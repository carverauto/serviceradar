import Foundation
import ServiceRadarCore
import Testing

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
        let first = try await app.hold(.refresh) { try await app.client.bootstrap() }
        let second = Task { try await app.client.bootstrap() }
        first.cancel()
        await app.server.resume(.refresh)
        _ = try await second.value
        await #expect(throws: APIError.cancelled) { try await first.value }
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

    @Test func waitsAsLongAsTheServerAsked() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.inject(.slowDown)
        await #expect(throws: APIError.serverUnavailable(retryAfter: 7)) { try await app.client.bootstrap() }
        app.clock.advance(3)
        await #expect(throws: APIError.serverUnavailable(retryAfter: 4)) { try await app.client.bootstrap() }
        #expect(await app.server.refreshRequests == 1)
        app.clock.advance(4)
        _ = try await app.client.bootstrap()
        #expect(await app.server.violations == [])
    }

    @Test func usesTheOldTokenDuringThePause() async throws {
        let app = try await SignedInFixture()
        app.clock.advance(FakeServer.accessLifetime - 30)
        await app.server.inject(.slowDown)
        _ = try await app.client.bootstrap()
        _ = try await app.client.bootstrap()
        #expect(await app.server.refreshRequests == 1)
        #expect(await app.server.apiRequests == 2)
    }

    /// The first wait is the longest pause. In the second the clock was moved back.
    @Test(arguments: [3600, -600])
    func noPauseStopsRefreshForGood(wait: TimeInterval) async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.setRetryAfter(1_000_000_000)
        await app.server.inject(.slowDown)
        await #expect(throws: APIError.serverUnavailable(retryAfter: 1_000_000_000)) {
            try await app.client.bootstrap()
        }
        app.clock.advance(wait)
        await app.server.rejectAccessTokens()
        _ = try await app.client.bootstrap()
    }

    @Test func aNewSessionStartsWithoutThePause() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        await app.server.inject(.slowDown)
        await #expect(throws: APIError.serverUnavailable(retryAfter: 7)) { try await app.client.bootstrap() }
        try await app.session.signIn(with: app.server.consent().code)
        await app.server.rejectAccessTokens()
        _ = try await app.client.bootstrap()
        #expect(await app.server.refreshRequests == 2)
    }

    @Test func aTokenThatExpiresDuringTheRefreshIsNotSent() async throws {
        let app = try await SignedInFixture()
        app.clock.advance(FakeServer.accessLifetime - 20)
        await app.server.inject(.offline)
        let request = try await app.hold(.refresh) { try await app.client.bootstrap() }
        app.clock.advance(30)
        await app.server.resume(.refresh)
        await #expect(throws: APIError.offline) { try await request.value }
        #expect(await app.server.apiRequests == 0)
    }

    @Test func aRevokedGrantEndsTheSession() async throws {
        let app = try await SignedInFixture()
        await app.server.revokeGrants()
        await #expect(throws: APIError.sessionEnded) { try await app.client.bootstrap() }
        #expect(app.store.tokens == nil)
        #expect(try await !app.session.isSignedIn())
    }

    @Test func onlyTheServerEndsASessionWithoutARefreshToken() async throws {
        let app = try await SignedInFixture()
        // The phone's clock is ahead, so the token already looks expired.
        try app.store.save(TokenPair(accessToken: "access-1", refreshToken: nil, expiresAt: app.clock.now - 1))
        _ = try await app.client.bootstrap()
        app.expireAccessToken()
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

    @Test func signOutRevokesOnceTheStorageCanBeRead() async throws {
        let app = try await SignedInFixture()
        app.store.setAvailable(false)
        await #expect(throws: APIError.storageUnavailable) { try await app.session.signOut() }
        app.store.setAvailable(true)
        try await app.session.signOut()
        #expect(app.store.tokens == nil)
        #expect(await app.server.isRevoked)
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

    @Test func anEmptyRefreshTokenIsNone() async throws {
        let clock = TestClock()
        let store = MemoryStore()
        try store.save(TokenPair(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: clock.now))
        let transport = StubTransport(
            200,
            body: Data(
                #"{"access_token":"access-2","token_type":"Bearer","expires_in":3600,"refresh_token":""}"#.utf8))
        let session = Session(endpoints: try oauthEndpoints(), transport: transport, store: store, now: { clock.now })
        // The API request gets the same answer and fails, after the refresh.
        _ = try? await APIClient(address: host01, transport: transport, session: session).bootstrap()
        #expect(store.tokens?.accessToken == "access-2")
        #expect(store.tokens?.refreshToken == "refresh-1")

        try await session.signIn(with: authorizationCode("code-1"))
        #expect(store.tokens?.accessToken == "access-2")
        #expect(store.tokens?.refreshToken == nil)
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

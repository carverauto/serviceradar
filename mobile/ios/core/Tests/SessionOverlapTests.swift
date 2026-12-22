import Foundation
import ServiceRadarCore
import Testing

/// Sign-in, sign-out and refresh at the same time.
@Suite struct SessionOverlapTests {
    @Test func aSessionThatEndsDuringSignInDoesNotStopTheNewOne() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        let (grant, code) = try await app.server.consent()
        let signIn = try await app.hold(.exchange) { try await app.session.signIn(with: code) }

        await #expect(throws: APIError.sessionEnded) { try await app.client.bootstrap() }
        await app.server.resume(.exchange)
        try await signIn.value
        #expect(await app.server.grant(of: app.store.tokens) == grant)
        #expect(await !app.server.isRevoked)
        _ = try await app.client.bootstrap()
    }

    /// User 1 signs in again, which closes the old grant. User 2 leaves it open, so the
    /// late refresh even succeeds.
    @Test(arguments: [1, 2])
    func aRefreshThatFinishesAfterSignInIsIgnored(user: Int) async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        let (grant, code) = try await app.server.consent(user: user)
        let signIn = try await app.hold(.exchange) { try await app.session.signIn(with: code) }
        let request = try await app.hold(.refresh) { try await app.client.bootstrap() }
        await app.server.resume(.exchange)
        try await signIn.value
        await app.server.resume(.refresh)

        await #expect(throws: APIError.sessionEnded) { try await request.value }
        #expect(await app.server.grant(of: app.store.tokens) == grant)
        #expect(await app.server.violations == [])
    }

    /// The answer to a request of the old session arrives when user 2 has signed in.
    @Test func aRefusedRequestDoesNotGoOnInANewSession() async throws {
        let app = try await SignedInFixture()
        let (_, code) = try await app.server.consent(user: 2)
        await app.server.rejectAccessTokens()
        let request = try await app.hold(.other) { try await app.client.bootstrap() }
        try await app.session.signIn(with: code)
        await app.server.resume(.other)
        await #expect(throws: APIError.sessionEnded) { try await request.value }
        #expect(await app.server.apiRequests == 1)
        _ = try await app.client.bootstrap()
    }

    @Test func aFailedSignInKeepsTheSessionAndItsRefresh() async throws {
        let app = try await SignedInFixture()
        let old = await app.server.grant(of: app.store.tokens)
        app.expireAccessToken()
        let request = try await app.hold(.refresh) { try await app.client.bootstrap() }
        let (_, code) = try await app.server.consent(user: 2)
        await app.server.inject(.offline)
        await #expect(throws: APIError.offline) { try await app.session.signIn(with: code) }
        await app.server.resume(.refresh)
        _ = try await request.value
        #expect(app.store.tokens?.refreshToken == "refresh-2")

        // Too late for the server to take the first refresh token again.
        app.expireAccessToken()
        _ = try await app.client.bootstrap()
        #expect(await app.server.grant(of: app.store.tokens) == old)
        #expect(await app.server.violations == [])
    }

    @Test func signOutDuringSignInWins() async throws {
        let app = try await SignedInFixture()
        let (_, code) = try await app.server.consent()
        let signIn = try await app.hold(.exchange) { try await app.session.signIn(with: code) }
        try await app.session.signOut()
        await app.server.resume(.exchange)

        await #expect(throws: APIError.sessionEnded) { try await signIn.value }
        #expect(app.store.tokens == nil)
        #expect(await app.server.isRevoked)
    }

    @Test func aRefreshThatFinishesAfterSignOutIsIgnored() async throws {
        let app = try await SignedInFixture()
        app.expireAccessToken()
        let request = try await app.hold(.refresh) { try await app.client.bootstrap() }
        // Offline, so the server still answers the refresh with a new pair.
        await app.server.inject(.offline)
        try await app.session.signOut()
        await app.server.resume(.refresh)

        await #expect(throws: APIError.sessionEnded) { try await request.value }
        #expect(app.store.tokens == nil)
        #expect(try await !app.session.isSignedIn())
    }

    @Test func aCancelledSignOutStillRevokesTheGrant() async throws {
        let app = try await SignedInFixture()
        let signOut = try await app.hold(.revocation) { try await app.session.signOut() }
        signOut.cancel()
        await app.server.resume(.revocation)
        try await signOut.value
        #expect(await app.server.isRevoked)
    }
}

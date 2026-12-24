import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

/// What happens to a signed-in installation after the sign-in.
@MainActor @Suite struct SessionLifeTests {
    let device = AppFixture()
    var app: AppModel { device.app }
    private let host = "host01.example.com"

    @Test func aRefreshThatIsUnderWayIsNotStartedAgain() async throws {
        try await device.signIn(to: host)
        let requests = device.network.requestedHosts.count
        device.network.isHolding = true
        app.refresh()
        try await device.wait { device.network.heldPaths.count == 1 }
        // Another panel learns at the same time that the session ended.
        app.refresh()
        device.network.displayName = "Example Operator 2"
        device.network.isHolding = false
        try await device.wait {
            guard case .ready(_, let bootstrap) = app.state else { return false }
            return bootstrap.account.name == "Example Operator 2"
        }
        #expect(device.network.requestedHosts.count == requests + 1)
    }

    @Test func aRelaunchOpensTheInstallationWithoutAsking() async throws {
        let installation = try await device.signIn(to: host)
        device.relaunch()
        app.start()
        #expect(app.state == .loading(installation))
        try await device.settle()
        try device.shown(host)
        #expect(device.browser.opened.count == 1)
    }

    @Test(arguments: [
        (FakeNetwork.Condition.offline, AppFailure.offline),
        (.untrusted, .untrustedCertificate),
        (.busy, .serverUnavailable(retryAfter: 30)),
        (.otherProduct, .notServiceRadar),
        (.apiLevel(2), .appTooOld),
        (.unavailable("added_later"), .signInUnavailable(.other)),
        (.accessDenied, .notAllowed),
    ])
    func aFailedLaunchKeepsTheSession(condition: FakeNetwork.Condition, failure: AppFailure) async throws {
        let installation = try await device.signIn(to: host)
        device.relaunch()
        device.network.set(condition, for: host)
        app.start()
        try await device.settle()
        #expect(app.state == .failed(failure, during: .open(installation)))
        #expect(device.storage.content.tokens[installation.id] != nil)

        device.network.set(.working, for: host)
        app.retry()
        try await device.settle()
        try device.shown(host)
        #expect(device.browser.opened.count == 1)
    }

    @Test(arguments: [true, false])
    func anEndedSessionLeadsBackToSignIn(isRunning: Bool) async throws {
        let other = try await device.signIn(to: "host02.example.com")
        let installation = try await device.signIn(to: host)
        device.network.revokeAll(at: host)
        if isRunning {
            app.refresh()
        } else {
            device.relaunch()
            app.start()
        }
        try await device.wait { app.state == .signIn(installation, .sessionEnded) }
        #expect(device.storage.content.data == [other.id])
        #expect(Set(device.storage.content.tokens.keys) == [other.id])
    }

    @Test func anEndedSessionDeletesTheMapTilesAlthoughItsDataStays() async throws {
        let installation = try await device.signIn(to: host)
        let deletions = device.storage.content.tileDeletions
        device.network.revokeAll(at: host)
        device.storage.lock(.data)
        device.relaunch()
        app.start()
        try await device.wait { app.state == .failed(.storageUnavailable, during: .signOut(installation)) }
        #expect(device.storage.content.tileDeletions == deletions + 1)
        #expect(device.storage.content.tokens[installation.id] == nil)
    }

    @Test func aRefreshThatFailsKeepsTheScreen() async throws {
        try await device.signIn(to: host)
        device.network.set(.offline, for: host)
        let requests = device.network.requestedHosts.count
        app.refresh()
        try await device.wait { device.network.requestedHosts.count > requests }
        try await device.letLateAnswersArrive()
        try device.shown(host)
    }

    @Test func aRefreshThatIsNoLongerAllowedSaysSo() async throws {
        let installation = try await device.signIn(to: host)
        device.network.set(.accessDenied, for: host)
        app.refresh()
        try await device.wait { app.state == .failed(.notAllowed, during: .open(installation)) }
        #expect(app.screens == nil)
        #expect(device.storage.content.tokens[installation.id] != nil)
    }

    @Test(arguments: [false, true])
    func signingOutDeletesTokensAndData(isOffline: Bool) async throws {
        let installation = try await device.signIn(to: host)
        if isOffline { device.network.set(.offline, for: host) }
        app.signOut()
        #expect(app.state == .signingOut(installation))
        try await device.settle()
        #expect(app.state == .signIn(installation, nil))
        #expect(device.storage.content.tokens.isEmpty && device.storage.content.data.isEmpty)
        #expect(device.network.hasOpenGrant(at: host) == isOffline)

        device.network.set(.working, for: host)
        app.signIn()
        try await device.settle()
        try device.shown(host)
    }

    /// What cannot be deleted keeps nothing else.
    @Test(arguments: [MemoryStorage.Part.tokens, .data, .tiles, .queries])
    func aSignOutThatLeavesSomethingBehindSaysSo(part: MemoryStorage.Part) async throws {
        let installation = try await device.signIn(to: host)
        device.storage.change { $0.queries[installation.id] = Data() }
        let tileDeletions = device.storage.content.tileDeletions
        device.storage.lock(part)
        app.signOut()
        try await device.settle()
        #expect(app.state == .failed(.storageUnavailable, during: .signOut(installation)))
        var stored = device.storage.content
        #expect(stored.tokens.isEmpty == (part != .tokens) && stored.data.isEmpty == (part != .data))
        #expect(stored.queries.isEmpty == (part != .queries))
        #expect((stored.tileDeletions == tileDeletions) == (part == .tiles))

        device.storage.unlock()
        app.retry()
        try await device.settle()
        #expect(app.state == .signIn(installation, nil))
        stored = device.storage.content
        #expect(stored.tokens.isEmpty && stored.data.isEmpty && stored.queries.isEmpty)
    }

    @Test func aSignOutThatFailedIsFinishedWhenTheInstallationIsOpenedAgain() async throws {
        let installation = try await device.signIn(to: host)
        device.storage.lock(.tokens)
        app.signOut()
        try await device.settle()
        app.open(installation)
        try await device.settle()
        #expect(app.state == .failed(.storageUnavailable, during: .open(installation)))

        device.storage.unlock()
        app.open(installation)
        try await device.settle()
        #expect(app.state == .signIn(installation, nil))
        #expect(device.storage.content.tokens.isEmpty)
    }

    /// A request the user left finds the session ended just before a new sign-in is done, and the
    /// app hears of it just after. The order is not certain, so this needs more than one try.
    @Test(arguments: 0..<20)
    func aLateEndOfTheSessionKeepsTheTokensOfANewSignIn(attempt: Int) async throws {
        try await device.signIn(to: host)
        device.network.isHolding = true
        app.refresh()
        try await device.wait { device.network.heldPaths.count == 1 }
        app.signOut()
        try await device.wait { device.network.heldPaths.last == "/oauth/revoke" }
        device.network.deliver(1)
        try await device.settle()
        app.signIn()
        try await device.wait { device.network.heldPaths.last == "/oauth/token" }

        device.network.isHolding = false
        await Task.yield()
        device.keepMainActorUntilTokensAreSaved()
        try await device.settle()
        try await device.letLateAnswersArrive()
        let installation = try device.shown(host)
        #expect(device.storage.content.tokens[installation.id] != nil)
    }

    @Test func aFirstLaunchDropsTokensOfADeletedApp() {
        device.storage.change {
            $0.tokens[UUID()] = TokenPair(accessToken: "a", refreshToken: nil, expiresAt: .distantFuture)
        }
        app.start()
        #expect(app.state == .connect)
        #expect(device.storage.content.tokens.isEmpty)
    }
}

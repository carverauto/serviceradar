import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

/// Requests that are under way when the user leaves an app with a lock.
@MainActor @Suite struct LockedRequestsTests {
    private static let bootstrap = "/api/mobile/v1/bootstrap"

    private let device: AppFixture
    private let line: PhoneLine
    private var app: AppModel { device.app }

    init() {
        let network = FakeNetwork()
        line = PhoneLine(to: network)
        device = AppFixture(network: network, transport: line)
    }

    /// From here on every request waits on the phone.
    private func signIn(lock delay: LockDelay? = .atOnce) async throws -> Screens {
        try await device.signIn(to: "host01.example.com")
        app.lock.change(to: delay)
        try await device.wait { app.lock.delay == delay }
        line.hold()
        return try #require(app.screens)
    }

    @Test func aRefreshEndsWithTheAppAndIsAskedAgainAfterTheUnlock() async throws {
        _ = try await signIn()
        app.refresh()
        #expect(await line.nextHeld() == Self.bootstrap)
        #expect(device.backgroundTime.held == 0)

        app.leftScreen()
        try #require(line.held.isEmpty, "it would be sent when the user comes back to the locked app")
        app.lock.returned()
        app.refresh()
        #expect(app.lock.isLocked)

        device.network.displayName = "Example Operator 2"
        app.lock.unlock()
        #expect(await line.nextHeld() == Self.bootstrap)
        #expect(line.held == [Self.bootstrap])
        line.letGo()
        try await device.wait {
            guard case .ready(_, let bootstrap) = app.state else { return false }
            return bootstrap.account.name == "Example Operator 2"
        }
    }

    @Test func aQueryEndsWithTheAppAndIsAskedAgainAfterTheUnlock() async throws {
        let screens = try await signIn()
        guard case .list(let devices)? = screens.first(of: .devices) else { throw CancellationError() }
        devices.load()
        #expect(await line.nextHeld() == "/api/query")

        app.leftScreen()
        try #require(line.held.isEmpty, "it would be sent when the user comes back to the locked app")
        app.lock.returned()
        app.lock.unlock()
        #expect(await line.nextHeld() == "/api/query")
        #expect(line.held == ["/api/query"])
    }

    /// The user has confirmed it, and nobody asks them again. The system lets the app run until the answer is here.
    @Test func whatTheUserHasDoneGoesOn() async throws {
        let screens = try await signIn()
        let actions = ["/api/mobile/v1/dashboards/favorite", "/api/mobile/v1/alerts/a-1/acknowledge"]
        screens.setFavorite(true, .authored, id: "d-2")
        #expect(await line.nextHeld() == actions[0])
        screens.changeAlert("a-1", title: "Disk full", .acknowledge)
        #expect(await line.nextHeld() == actions[1])

        app.leftScreen()
        app.lock.returned()
        #expect(app.lock.isLocked)
        #expect(line.held == actions)
        #expect(device.backgroundTime.held == 2)
        line.letGo()
        try await device.wait { screens.changingAlerts.isEmpty }
        #expect(device.network.explore.actions == [actions[1]])
        try await device.wait { device.network.dashboards.favorites.contains("d-2") }
        #expect(line.sent.filter(actions.contains) == actions)
        try await device.wait { device.backgroundTime.held == 0 }
    }

    /// The server takes a refresh token once, so a lost answer would sign the user out.
    @Test func newTokensAreStoredAlthoughTheAppIsLocked() async throws {
        _ = try await signIn()
        device.clock.advance(by: 3_600)
        app.refresh()
        #expect(await line.nextHeld() == "/oauth/token")

        app.leftScreen()
        app.lock.returned()
        #expect(line.held == ["/oauth/token"])
        #expect(device.backgroundTime.held == 1)
        line.letGo()
        try await device.wait {
            device.storage.content.tokens.values.map(\.expiresAt) == [device.clock.now + 3_600]
        }
        try await device.wait { device.backgroundTime.held == 0 }
        #expect(app.lock.isLocked && line.held.isEmpty)

        app.lock.unlock()
        #expect(await line.nextHeld() == Self.bootstrap)
    }

    /// As a map does with its tiles when the user waits long before the unlock.
    @Test func aReadThatNobodyWantsAnyMoreDoesNotWaitForTheUnlock() async throws {
        _ = try await signIn()
        app.leftScreen()
        app.lock.returned()
        let lock = app.lock
        var isWaiting = false
        let read = Task {
            isWaiting = true
            return try await lock.reading { true }
        }
        try await device.wait { isWaiting }
        read.cancel()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(lock.isLocked)
    }

    @Test func anAppWithoutALockGoesOnAsking() async throws {
        _ = try await signIn(lock: nil)
        app.refresh()
        #expect(await line.nextHeld() == Self.bootstrap)
        app.leftScreen()
        #expect(line.held == [Self.bootstrap])
    }
}

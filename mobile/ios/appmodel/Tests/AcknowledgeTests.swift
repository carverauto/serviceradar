import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarExplore
import Testing

/// What happens to an answer of the user that is not at the server yet.
@MainActor @Suite struct AcknowledgeTests {
    private let device = AppFixture()
    private var server: FakeExplore { device.network.explore }

    private func signIn() async throws -> Screens {
        try await device.signIn(to: "host01.example.com")
        return try #require(device.app.screens)
    }

    /// The user cannot take them back any more, and the app may never be opened again.
    @Test func leavingTheAppSendsWhatWaits() async throws {
        let screens = try await signIn()
        device.app.lock.change(to: .atOnce)
        try await device.wait { device.app.lock.delay == .atOnce }

        screens.acknowledge(["a-1", "a-2"].map { AlertLink(id: $0, title: "Alert \($0)") })
        #expect(screens.undo != nil)
        device.user.leave(device.app, for: 0)
        #expect(screens.undo == nil && device.app.lock.isLocked)
        try await device.wait("both are sent while the app is locked") { server.actions.count == 2 }
        #expect(server.actions == ["a-1", "a-2"].map { "/api/mobile/v1/alerts/\($0)/acknowledge" })
    }

    /// The list left the server before the user did something about one of its alerts.
    @Test func anOlderAnswerDoesNotTakeBackAnAcknowledgement() async throws {
        device.network.permissions = ["observability.alerts.view"]
        server.rows = [FakeExplore.alert("a-1"), FakeExplore.alert("a-2")]
        let screens = try await signIn()
        func statuses() -> [Alert.Status]? { screens.board.state.open?.alerts.map(\.status) }
        await screens.board.refresh(.badge)
        #expect(statuses() == [.pending, .pending])

        device.network.isHolding = true
        let refresh = Task { await screens.board.refresh(.badge) }
        try await device.wait { device.network.heldPaths == ["/api/query"] }
        screens.changeAlert("a-1", title: "Alert a-1", .acknowledge)
        try await device.wait { device.network.heldPaths.count == 2 }
        device.network.deliver(1)
        try await device.wait { screens.changingAlerts.isEmpty }
        #expect(statuses() == [.acknowledged, .pending])

        device.network.isHolding = false
        await refresh.value
        #expect(!screens.board.isAsking && statuses() == [.acknowledged, .pending])
    }
}

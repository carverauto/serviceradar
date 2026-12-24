import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@MainActor @Suite struct AccessTests {
    @Test(arguments: [
        (["dashboards", "devices", "flows", "cameras"], [], AppTab.allCases),
        (
            ["dashboards", "devices", "flows: permission_required", "cameras: permission_required"],
            ["observability.logs.manage"], [.home, .dashboards, .devices]
        ),
        (
            [
                "dashboards: permission_required", "devices: permission_required", "flows: permission_required",
                "cameras: added_later",
            ], [], [.home, .cameras]
        ),
        // Observe holds several lists, and one is enough, also one that is closed.
        (
            [
                "dashboards: permission_required", "devices: permission_required", "flows: starrocks_required",
                "cameras: permission_required",
            ], [], [.home, .observe]
        ),
        (
            [
                "dashboards: permission_required", "devices: permission_required", "flows: permission_required",
                "cameras: permission_required",
            ], ["observability.alerts.view"], [.home, .observe]
        ),
    ])
    func hidesOnlyTheTabsTheUserMayNotUse(features: [String], permissions: [String], tabs: [AppTab]) async throws {
        #expect(AppTab.visible(for: try await bootstrap(features: features, permissions: permissions)) == tabs)
    }

    /// The server refuses the rest, so a link to it would only lead to an error.
    @Test func linksAndSectionsNeedTheirPermission() async throws {
        let nothing = ExploreAccess(
            try await bootstrap(features: ["devices: permission_required", "camera_live_view: permission_required"]))
        #expect(!nothing.canOpen(.device(id: "a")) && !nothing.canOpen(.alert(id: "a")) && !nothing.canChangeAlerts)
        #expect(nothing.canOpen(.dashboard(.authored, id: "a")))
        #expect(DeviceSection.visible(for: nothing) == [.availability, .interfaces])

        let some = ExploreAccess(
            try await bootstrap(
                features: ["devices", "flows: starrocks_required", "camera_live_view: webrtc_disabled"],
                permissions: [
                    "observability.alerts.view", "observability.alerts.manage", "observability.events.view",
                ]))
        #expect(some.canOpen(.device(id: "a")) && some.canOpen(.alert(id: "a")) && some.canChangeAlerts)
        #expect(DeviceSection.visible(for: some) == [.availability, .alerts, .interfaces, .cameras, .links])
        #expect(!some.canSee(.flows) && !some.canSee(.logs))
    }

    @Test func saysWhyAnAreaIsClosed() async throws {
        let bootstrap = try await bootstrap(features: [
            "dashboards", "flows: starrocks_required", "cameras: added_later",
        ])
        #expect(bootstrap.access(to: .dashboards) == .available)
        #expect(bootstrap.access(to: .flows) == .unavailable("Flows need StarRocks on this installation."))
        #expect(bootstrap.access(to: .cameras) == .unavailable("Cameras are not available on this installation."))
        // An installation that does not list the area does not offer it.
        #expect(bootstrap.access(to: .devices) == .unavailable("Devices are not available on this installation."))
    }

    @Test(arguments: ["Example Operator", "", nil])
    func theAccountAlwaysHasAName(displayName: String?) async throws {
        let account = try await bootstrap(displayName: displayName).account
        #expect(
            account.name == (displayName == "Example Operator" ? "Example Operator" : "operator@host01.example.com"))
        #expect(account.email == "operator@host01.example.com")
    }

    private func bootstrap(
        displayName: String? = nil, features: [String] = [], permissions: [String] = []
    ) async throws -> Bootstrap {
        let device = AppFixture()
        device.network.permissions = permissions
        device.network.displayName = displayName
        device.network.features = features
        try await device.signIn(to: "host01.example.com")
        guard case .ready(_, let bootstrap) = device.app.state else { throw CancellationError() }
        return bootstrap
    }
}

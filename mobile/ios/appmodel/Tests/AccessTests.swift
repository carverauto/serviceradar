import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

@MainActor @Suite struct AccessTests {
    @Test(arguments: [
        (["dashboards", "devices", "observability", "flows", "cameras"], AppTab.allCases),
        (
            ["dashboards", "devices", "observability", "flows: starrocks_required", "cameras: permission_required"],
            [.home, .dashboards, .devices, .observe]
        ),
        (
            [
                "dashboards: permission_required", "devices: permission_required",
                "observability: permission_required", "flows: permission_required", "cameras: added_later",
            ], [.home, .cameras]
        ),
        // Observe holds two areas, and one is enough.
        (
            [
                "dashboards: permission_required", "devices: permission_required",
                "observability: permission_required", "flows: starrocks_required", "cameras: permission_required",
            ], [.home, .observe]
        ),
    ])
    func hidesOnlyTheTabsTheUserMayNotUse(features: [String], tabs: [AppTab]) async throws {
        #expect(AppTab.visible(for: try await bootstrap(features: features)) == tabs)
    }

    @Test func saysWhyAnAreaIsClosed() async throws {
        let bootstrap = try await bootstrap(features: [
            "dashboards", "observability: permission_required", "flows: starrocks_required", "cameras: added_later",
        ])
        #expect(bootstrap.access(to: .dashboards) == .available)
        #expect(bootstrap.access(to: .observability) == .hidden)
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

    private func bootstrap(displayName: String? = nil, features: [String] = []) async throws -> Bootstrap {
        let device = AppFixture()
        device.network.displayName = displayName
        device.network.features = features
        try await device.signIn(to: "host01.example.com")
        guard case .ready(_, let bootstrap) = device.app.state else { throw CancellationError() }
        return bootstrap
    }
}

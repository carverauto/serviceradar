import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

@MainActor @Suite struct AccessTests {
    @Test(arguments: [
        (["dashboards"], AppTab.allCases),
        (["dashboards: permission_required"], [.home]),
        // One that is closed says why.
        (["dashboards: starrocks_required"], [.home, .dashboards]),
        ([], [.home, .dashboards]),
    ])
    func hidesOnlyTheTabsTheUserMayNotUse(features: [String], tabs: [AppTab]) async throws {
        #expect(AppTab.visible(for: try await bootstrap(features: features)) == tabs)
    }

    @Test func saysWhyAnAreaIsClosed() async throws {
        #expect(try await bootstrap(features: ["dashboards"]).access(to: .dashboards) == .available)
        #expect(
            try await bootstrap(features: ["dashboards: starrocks_required"]).access(to: .dashboards)
                == .unavailable("Dashboards need StarRocks on this installation."))
        #expect(
            try await bootstrap(features: ["dashboards: added_later"]).access(to: .dashboards)
                == .unavailable("Dashboards are not available on this installation."))
        // An installation that does not list the area does not offer it.
        #expect(
            try await bootstrap().access(to: .dashboards)
                == .unavailable("Dashboards are not available on this installation."))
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

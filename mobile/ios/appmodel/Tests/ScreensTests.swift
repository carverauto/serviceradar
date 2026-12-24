import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// How the user gets from one screen to another, and what changes on all of them.
@MainActor @Suite struct ScreensTests {
    private let device = AppFixture()
    private let host = "host01.example.com"
    private var asked: [String] { device.network.dashboards.requests }

    private func signIn() async throws -> Screens {
        try await device.signIn(to: host)
        return try #require(device.app.screens)
    }

    private func root(_ screens: Screens) async throws -> FolderScreen {
        guard case .folder(let root)? = screens.first(of: .dashboards) else { throw CancellationError() }
        await root.load()
        return root
    }

    private func entry(_ id: String, on folder: FolderScreen) throws -> DashboardEntry {
        try #require(folder.list.pages.flatMap(\.dashboards).first { $0.id == id })
    }

    private func see(_ screen: DashboardScreen) async throws {
        screen.load()
        try await device.wait { screen.open != nil || screen.failure != nil }
    }

    @Test func eachTabKeepsItsOwnWay() async throws {
        let screens = try await signIn()
        #expect(asked.isEmpty)
        let root = try await root(screens)

        screens.openFolder("f-1", title: "SITE01", in: .dashboards)
        guard case .folder(let folder)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        await folder.load()
        screens.open(try entry("d-2", on: folder), in: .dashboards)
        // A second tap, and one on a dashboard that only the browser can show.
        screens.open(try entry("d-2", on: folder), in: .dashboards)
        screens.open(try entry("d-3", on: folder), in: .dashboards)
        #expect(screens.path(of: .dashboards).map(\.feature) == [.dashboardCatalog, .dashboardView])
        #expect(screens.path(of: .home).isEmpty)

        // A tap on the way back leads to the folder as it was left.
        let requests = asked.count
        screens.openFolder("f-1", title: "SITE01", in: .dashboards)
        #expect(screens.path(of: .dashboards) == [.folder(folder)])
        screens.openSearch(in: .dashboards)
        screens.openSearch(in: .dashboards)
        #expect(screens.path(of: .dashboards).map(\.feature) == [.dashboardCatalog, .dashboardSearch])
        screens.openFolder(nil, title: "", in: .dashboards)
        #expect(screens.path(of: .dashboards).isEmpty && screens.first(of: .dashboards) == .folder(root))
        await root.load()
        #expect(asked.count == requests)

        screens.openFolder("f-1", title: "SITE01", in: .dashboards)
        screens.setPath([], of: .dashboards)
        #expect(screens.path(of: .dashboards).isEmpty && screens.first(of: .dashboards) == .folder(root))
    }

    @Test func aPackageWithAMobileViewIsADashboardOfItsOwnType() async throws {
        let screens = try await signIn()
        screens.open(try entry("d-4", on: try await root(screens)), in: .dashboards)
        guard case .dashboard(let package)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        try await see(package)
        #expect(asked.last == "/package/d-4" && package.fullDashboard == "/dashboard/d-4")
        screens.setFavorite(true, .package, id: "d-4")
        try await device.wait { package.isFavorite == true }

        // A row of a map can lead to an authored dashboard with any ID.
        screens.openDashboard(.authored, id: "d-4", title: "SITE01", in: .dashboards)
        guard case .dashboard(let authored)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        #expect(authored !== package && authored.title == "SITE01" && authored.fullDashboard == nil)
        try await see(authored)
        #expect(asked.contains("/authored/d-4"))

        // Or to a package that only the browser can show.
        screens.openDashboard(.package, id: "d-3", title: "SITE02", in: .dashboards)
        guard case .dashboard(let unknown)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        try await see(unknown)
        #expect(unknown.failure == .notFound && unknown.fullDashboard == "/dashboards/d-3")
    }

    @Test func aDashboardThatWasChangedIsLoadedAgain() async throws {
        let screens = try await signIn()
        device.network.dashboards.panels = ["p-1"]
        screens.open(try entry("d-1", on: try await root(screens)), in: .dashboards)
        guard case .dashboard(let screen)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        try await see(screen)
        let before = try #require(screen.open)

        // The definition is the same, so asking for it once is enough.
        var requests = asked.count
        await before.reload()
        try await device.wait { asked.count == requests + 2 }
        try await device.letLateAnswersArrive()
        #expect(screen.open === before && before.states["p-1"]?.failure == .notFound)
        #expect(asked.count == requests + 2)

        device.network.dashboards.panels = ["p-2"]
        await before.reload()
        try await device.wait { screen.open !== before }
        #expect(screen.open?.dashboard.panels.map(\.id) == ["p-2"] && screen.open?.states.isEmpty == true)

        // The dashboard itself is gone.
        requests = asked.count
        device.network.dashboards.refusal = 404
        await screen.open?.reload()
        try await device.wait { screen.failure != nil }
        #expect(screen.open == nil && screen.failure == .notFound)
    }

    @Test func aFavoriteChangesEverywhereOnceTheServerHasIt() async throws {
        let screens = try await signIn()
        guard case .favorites(nil, let home)? = screens.first(of: .home) else { return #expect(Bool(false)) }
        await home.load()
        let root = try await root(screens)
        screens.open(try entry("d-2", on: root), in: .dashboards)
        guard case .dashboard(let dashboard)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        try await see(dashboard)
        #expect(dashboard.isFavorite == false)
        func onHome() -> [String] {
            home.favorites(installation: host).sections.flatMap { $0.rows.map(\.title) }
        }

        screens.setFavorite(true, .authored, id: "d-2")
        // A second tap before the answer.
        screens.setFavorite(false, .authored, id: "d-2")
        try await device.wait { onHome() == ["Dashboard d-1", "Dashboard d-2"] }
        #expect(dashboard.isFavorite == true)
        #expect(try entry("d-2", on: root).isFavorite)

        screens.setFavorite(false, .authored, id: "d-1")
        try await device.wait { onHome() == ["Dashboard d-2"] }

        device.network.set(.offline, for: host)
        screens.setFavorite(false, .authored, id: "d-2")
        try await device.wait { screens.favoriteNotSaved == .offline }
        #expect(dashboard.isFavorite == true)
        screens.dismissFavoriteNotSaved()
        #expect(screens.favoriteNotSaved == nil)
    }

    @Test func theSearchWaitsUntilTheUserStopsTyping() async throws {
        let screens = try await signIn()
        screens.openSearch(in: .dashboards)
        guard case .search(let search)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        for text in ["u", "up", "up ", "uplink"] { search.text = text }
        #expect(search.query.isEmpty)
        try await device.wait { !search.list.pages.isEmpty }
        #expect(asked.count == 1 && asked[0].contains("q=uplink"))

        search.text = "uplink "
        search.text = " "
        #expect(search.query.isEmpty && search.list.pages.isEmpty)
        #expect(asked.count == 1)
    }

    @Test func homeIsWhatTheServerSaysAndFollowsIt() async throws {
        device.network.homeDashboard = #"{"id":"d-1","path":"/dashboard/d-1","title":"Uplinks","type":"authored"}"#
        let screens = try await signIn()
        let first = try #require(screens.first(of: .home))
        guard case .home(let dashboard) = first else { return #expect(Bool(false)) }
        #expect(dashboard.title == "Uplinks" && dashboard.id == "d-1")

        // The same dashboard leaves the screen as it is.
        try await refresh()
        #expect(screens.first(of: .home) == first)

        device.network.homeDashboard = #"{"id":"d-4","path":"/dashboards/d-4","title":"Site map","type":"package"}"#
        try await refresh()
        guard case .home(let map)? = screens.first(of: .home) else { return #expect(Bool(false)) }
        #expect(map.title == "Site map" && map.type == .package)
        try await see(map)
        #expect(screens.first(of: .home) == .home(map) && map.open != nil)
        // A row of the map leads to the map itself.
        screens.openDashboard(.package, id: "d-4", title: "SITE01", in: .home)
        #expect(screens.path(of: .home).isEmpty)

        // Only the browser can show this one, which the app learns when it asks.
        device.network.homeDashboard = #"{"id":"d-3","path":"/dashboards/d-3","title":"Old map","type":"package"}"#
        try await refresh()
        guard case .home(let old)? = screens.first(of: .home) else { return #expect(Bool(false)) }
        try await see(old)
        guard case .favorites(let link?, _)? = screens.first(of: .home) else { return #expect(Bool(false)) }
        #expect(link.title == "Old map" && link.webPath == "/dashboards/d-3")

        device.network.features = ["dashboards: permission_required"]
        try await refresh()
        let text = "Your account may not see dashboards. Ask an administrator for access."
        #expect(screens.first(of: .home) == .noDashboards(text))
        #expect(device.app.screens === screens)
    }

    /// Waits until the app has the answer, which a new name of the user shows. Until then it asks nothing more.
    private func refresh() async throws {
        let name = "Operator after request \(device.network.requestedHosts.count)"
        device.network.displayName = name
        device.app.refresh()
        try await device.wait {
            guard case .ready(_, let bootstrap) = device.app.state else { return false }
            return bootstrap.account.name == name
        }
    }

    @Test func anEndedSessionOnAnyScreenLeadsToSignIn() async throws {
        let screens = try await signIn()
        device.network.revokeAll(at: host)
        _ = try await root(screens)
        try await device.wait {
            if case .signIn(_, .sessionEnded) = device.app.state { true } else { false }
        }
        #expect(device.app.screens == nil)
    }

    @Test func nothingOfAnInstallationIsOpenInTheNextOne() async throws {
        let left = try await signIn()
        left.openFolder("f-1", title: "SITE01", in: .dashboards)
        try await device.signIn(to: "host02.example.com")
        let screens = try #require(device.app.screens)
        #expect(screens !== left && screens.path(of: .dashboards).isEmpty)
        let earlier = device.network.requestedHosts.count
        _ = try await root(screens)
        #expect(Set(device.network.requestedHosts.dropFirst(earlier)) == ["host02.example.com"])
    }

    @Test func theDashboardsCloseWhileTheUserMayNotSeeThem() async throws {
        let screens = try await signIn()
        let root = screens.first(of: .dashboards)
        screens.openFolder("f-1", title: "SITE01", in: .dashboards)
        device.network.features = ["dashboards: permission_required"]
        device.app.refresh()
        try await device.wait {
            if case .noDashboards? = screens.first(of: .home) { true } else { false }
        }
        #expect(screens.path(of: .dashboards).isEmpty && screens.first(of: .dashboards) != root)
    }

    @Test func aScreenTheUserLeftAsksForNothingMore() async throws {
        let screens = try await signIn()
        device.network.dashboards.panels = ["p-1"]
        screens.open(try entry("d-1", on: try await root(screens)), in: .dashboards)
        guard case .dashboard(let screen)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        try await see(screen)
        let open = try #require(screen.open)
        screens.setPath([], of: .dashboards)
        let requests = asked.count
        await open.reload()
        #expect(asked.count == requests)
    }

    @Test func aDashboardThatCouldNotBeOpenedCanBeTriedAgain() async throws {
        let screens = try await signIn()
        screens.open(try entry("d-1", on: try await root(screens)), in: .dashboards)
        guard case .dashboard(let screen)? = screens.path(of: .dashboards).last else { return #expect(Bool(false)) }
        device.network.dashboards.refusal = 404
        try await see(screen)
        #expect(screen.failure == .notFound && screen.title == "Dashboard d-1")
        device.network.dashboards.refusal = nil
        try await see(screen)
        #expect(screen.failure == nil && screen.open?.dashboard.id == "d-1")
    }
}

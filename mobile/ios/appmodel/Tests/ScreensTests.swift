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
        guard case .explore(let root)? = screens.first(of: .explore) else { throw CancellationError() }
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

        screens.openFolder("f-1", title: "SITE01", in: .explore)
        guard case .folder(let folder)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        await folder.load()
        screens.open(try entry("d-2", on: folder), in: .explore)
        // A second tap, and one on a dashboard that only the browser can show.
        screens.open(try entry("d-2", on: folder), in: .explore)
        screens.open(try entry("d-3", on: folder), in: .explore)
        #expect(screens.path(of: .explore).map(\.feature) == [.dashboardCatalog, .dashboardView])
        #expect(screens.path(of: .home).isEmpty)

        // A tap on the way back leads to the folder as it was left.
        let requests = asked.count
        screens.openFolder("f-1", title: "SITE01", in: .explore)
        #expect(screens.path(of: .explore) == [.folder(folder)])
        screens.openSearch(in: .explore)
        screens.openSearch(in: .explore)
        #expect(screens.path(of: .explore).map(\.feature) == [.dashboardCatalog, .dashboardSearch])
        screens.openFolder(nil, title: "", in: .explore)
        // The start of Explore has this folder already.
        #expect(screens.path(of: .explore) == [.folder(root)])
        await root.load()
        #expect(asked.count == requests)

        screens.openFolder("f-1", title: "SITE01", in: .explore)
        screens.setPath([], of: .explore)
        #expect(screens.path(of: .explore).isEmpty && screens.first(of: .explore) == .explore(root))
    }

    @Test func aPackageWithAMobileViewIsADashboardOfItsOwnType() async throws {
        let screens = try await signIn()
        screens.open(try entry("d-4", on: try await root(screens)), in: .explore)
        guard case .dashboard(let package)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        try await see(package)
        #expect(asked.last == "/package/d-4" && package.fullDashboard == "/dashboard/d-4")
        screens.setFavorite(true, .package, id: "d-4")
        try await device.wait { package.isFavorite == true }

        // A row of a map can lead to an authored dashboard with any ID.
        screens.openDashboard(.authored, id: "d-4", title: "SITE01", in: .explore)
        guard case .dashboard(let authored)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        #expect(authored !== package && authored.title == "SITE01" && authored.fullDashboard == nil)
        try await see(authored)
        #expect(asked.contains("/authored/d-4"))

        // Or to a package that only the browser can show.
        screens.openDashboard(.package, id: "d-3", title: "SITE02", in: .explore)
        guard case .dashboard(let unknown)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        try await see(unknown)
        #expect(unknown.failure == .notFound && unknown.fullDashboard == "/dashboards/d-3")
    }

    @Test func aDashboardThatWasChangedIsLoadedAgain() async throws {
        let screens = try await signIn()
        device.network.dashboards.panels = ["p-1"]
        screens.open(try entry("d-1", on: try await root(screens)), in: .explore)
        guard case .dashboard(let screen)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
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
        let root = try await root(screens)
        screens.open(try entry("d-2", on: root), in: .explore)
        guard case .dashboard(let dashboard)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        try await see(dashboard)
        #expect(dashboard.isFavorite == false)
        func favorites() -> [String] {
            root.favorites(installation: host).sections.flatMap { $0.rows.map(\.title) }
        }

        screens.setFavorite(true, .authored, id: "d-2")
        // A second tap before the answer.
        screens.setFavorite(false, .authored, id: "d-2")
        try await device.wait { favorites() == ["Dashboard d-1", "Dashboard d-2"] }
        #expect(dashboard.isFavorite == true)
        #expect(try entry("d-2", on: root).isFavorite)

        screens.setFavorite(false, .authored, id: "d-1")
        try await device.wait { favorites() == ["Dashboard d-2"] }

        device.network.set(.offline, for: host)
        screens.setFavorite(false, .authored, id: "d-2")
        try await device.wait { screens.favoriteNotSaved == .offline }
        #expect(dashboard.isFavorite == true)
        screens.dismissFavoriteNotSaved()
        #expect(screens.favoriteNotSaved == nil)
    }

    @Test func theSearchWaitsUntilTheUserStopsTyping() async throws {
        let screens = try await signIn()
        screens.openSearch(in: .explore)
        guard case .search(let search)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        for text in ["u", "up", "up ", "uplink"] { search.text = text }
        #expect(search.query.isEmpty)
        try await device.wait { !search.list.pages.isEmpty }
        #expect(asked.count == 1 && asked[0].contains("q=uplink"))

        search.text = "uplink "
        search.text = " "
        #expect(search.query.isEmpty && search.list.pages.isEmpty)
        #expect(asked.count == 1)
    }

    @Test func theHomeDashboardIsWhatTheServerSaysAndFollowsIt() async throws {
        device.network.homeDashboard = #"{"id":"d-1","path":"/dashboard/d-1","title":"Uplinks","type":"authored"}"#
        let screens = try await signIn()
        #expect(screens.homeDashboard?.title == "Uplinks")
        screens.openHomeDashboard(in: .explore)
        let first = screens.path(of: .explore)
        guard case .dashboard(let dashboard)? = first.last else { return #expect(Bool(false)) }
        #expect(dashboard.title == "Uplinks" && dashboard.id == "d-1" && dashboard.type == .authored)

        // The same answer leaves the screens as they are.
        try await refresh()
        #expect(screens.path(of: .explore) == first)

        device.network.homeDashboard = #"{"id":"d-4","path":"/dashboards/d-4","title":"","type":"package"}"#
        try await refresh()
        #expect(screens.homeDashboard?.title == "Home dashboard" && screens.homeDashboard?.type == .package)

        device.network.features = ["dashboards: permission_required"]
        try await refresh()
        #expect(screens.homeDashboard == nil && screens.dashboards == .hidden)
        #expect(device.app.screens === screens)
    }

    @Test func homeFollowsThePermissions() async throws {
        let cameras = ["cameras", "devices: permission_required"]
        device.network.features = cameras
        let screens = try await signIn()
        guard case .cameras? = screens.first(of: .home) else { return #expect(Bool(false)) }

        device.network.features = ["cameras", "devices"]
        try await refresh()
        #expect(screens.first(of: .home) == .state(screens.board))

        device.network.features = cameras
        try await refresh()
        guard case .cameras? = screens.first(of: .home) else { return #expect(Bool(false)) }
    }

    /// Waits for the answer, which can leave everything as it is.
    private func refresh() async throws {
        let requests = device.network.requestedHosts.count
        device.app.refresh()
        try await device.wait { device.network.requestedHosts.count > requests }
        try await device.letLateAnswersArrive()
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
        left.openFolder("f-1", title: "SITE01", in: .explore)
        try await device.signIn(to: "host02.example.com")
        let screens = try #require(device.app.screens)
        #expect(screens !== left && screens.path(of: .explore).isEmpty)
        let earlier = device.network.requestedHosts.count
        _ = try await root(screens)
        #expect(Set(device.network.requestedHosts.dropFirst(earlier)) == ["host02.example.com"])
    }

    @Test func aDashboardThatCouldNotBeOpenedCanBeTriedAgain() async throws {
        let screens = try await signIn()
        screens.open(try entry("d-1", on: try await root(screens)), in: .explore)
        guard case .dashboard(let screen)? = screens.path(of: .explore).last else { return #expect(Bool(false)) }
        device.network.dashboards.refusal = 404
        try await see(screen)
        #expect(screen.failure == .notFound && screen.title == "Dashboard d-1")
        device.network.dashboards.refusal = nil
        try await see(screen)
        #expect(screen.failure == nil && screen.open?.dashboard.id == "d-1")
    }
}

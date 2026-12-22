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

        // The same answer leaves the screen as it is.
        try await refresh()
        #expect(screens.first(of: .home) == first)

        device.network.homeDashboard = #"{"id":"m","path":"/dashboards/map","title":"Site map","type":"package"}"#
        try await refresh()
        guard case .favorites(let link?, _)? = screens.first(of: .home) else { return #expect(Bool(false)) }
        #expect(link.title == "Site map" && link.webPath == "/dashboards/map")

        device.network.features = ["dashboards: permission_required"]
        try await refresh()
        let text = "Your account may not see dashboards. Ask an administrator for access."
        #expect(screens.first(of: .home) == .noDashboards(text))
        #expect(device.app.screens === screens)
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
        left.openFolder("f-1", title: "SITE01", in: .dashboards)
        try await device.signIn(to: "host02.example.com")
        let screens = try #require(device.app.screens)
        #expect(screens !== left && screens.path(of: .dashboards).isEmpty)
        let earlier = device.network.requestedHosts.count
        _ = try await root(screens)
        #expect(Set(device.network.requestedHosts.dropFirst(earlier)) == ["host02.example.com"])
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

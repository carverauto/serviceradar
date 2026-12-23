import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The screens of the installation the user is signed in to. Each tab has a path from its first
/// screen to the one it shows, and keeps it while the user is on another tab.
@MainActor @Observable
public final class Screens {
    private struct Change: Hashable {
        let type: DashboardType
        let id: String
    }

    /// Why the last change of a favorite was not saved.
    public private(set) var favoriteNotSaved: APIError?

    /// What the user may see apart from dashboards.
    public private(set) var access: ExploreAccess
    public private(set) var dashboards: Access
    public private(set) var homeDashboard: HomeDashboard?
    /// Home, the badge and the red bar.
    public let board: StateBoard
    public var savedQueries: SavedQueryStore { source.saved }

    /// The IDs of the alerts that an action is changing.
    public internal(set) var changingAlerts: Set<String> = []
    /// How an action ended whose alert is no longer on any screen.
    public internal(set) var alertResult: AlertResult?
    /// Acknowledgements that the user can still take back.
    public internal(set) var undo: AcknowledgeUndo?
    /// Goes up when the server took an acknowledgement, once for several.
    public internal(set) var acknowledgements = 0
    /// What the user is asked before an alert is resolved.
    public internal(set) var question: ResolveQuestion?
    @ObservationIgnored var undoTime: Task<Void, Never>?
    @ObservationIgnored var sending: Task<Void, Never>?

    var paths: [AppTab: [Screen]]
    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored let source: ExploreSource
    @ObservationIgnored let cameras: CameraSource
    @ObservationIgnored private var changing: Set<Change> = []

    init(api: DashboardsAPI, source: ExploreSource, cameras: CameraSource, bootstrap: Bootstrap) {
        self.api = api
        self.source = source
        self.cameras = cameras
        access = ExploreAccess(bootstrap)
        dashboards = bootstrap.access(to: .dashboards)
        homeDashboard = HomeDashboard(bootstrap)
        board = StateBoard(source: source, access: StateAccess(bootstrap))
        paths = [
            .alerts: [.alerts(AlertsScreen(source: source, board: board))],
            .devices: [.devices(DevicesScreen(source: source))],
            .cameras: [.cameras(CameraListScreen(source: source, cameras: cameras))],
            .explore: [.explore(FolderScreen(id: nil, title: "", api: api))],
        ]
        cameras.stills.isAllowed = access.cameras.live != .hidden
        paths[.home] = [firstOfHome()]
    }

    /// Who sees neither devices nor alerts has the cameras on Home.
    private func firstOfHome() -> Screen {
        if !board.state.access.hasDevices, !board.state.access.hasAlerts, access.cameras.canOpen {
            return .cameras(CameraListScreen(source: source, cameras: cameras))
        }
        return .state(board)
    }

    public func first(of tab: AppTab) -> Screen? { paths[tab]?.first }

    /// The screens after the first one. The last one is on top.
    public func path(of tab: AppTab) -> [Screen] { Array(paths[tab, default: []].dropFirst()) }

    /// The user went back.
    public func setPath(_ path: [Screen], of tab: AppTab) {
        if let first = first(of: tab) { paths[tab] = [first] + path }
    }

    /// What `open` opens takes the place of all that is open in the tab. When it is the first of that already, the user
    /// goes back to it.
    public func replacePath(of tab: AppTab, _ open: () -> Void) {
        let before = path(of: tab)
        setPath([], of: tab)
        open()
        if let first = before.first, path(of: tab).first?.shows(sameAs: first) == true { setPath([first], of: tab) }
    }

    /// Opens a dashboard. One that runs only in the browser has no screen.
    public func open(_ entry: DashboardEntry, in tab: AppTab) {
        guard entry.opensInApp else { return }
        open(DashboardScreen(entry.type, id: entry.id, title: entry.title, folderID: entry.folderID, api: api), tab)
    }

    /// Opens the dashboard that a row of a map leads to. `title` is what to show until it is here.
    public func openDashboard(_ type: DashboardType, id: String, title: String, in tab: AppTab) {
        open(DashboardScreen(type, id: id, title: title, folderID: nil, api: api), tab)
    }

    private func open(_ next: DashboardScreen, _ tab: AppTab) {
        switch paths[tab]?.last {
        // A second tap, or a row of a map that leads to its own dashboard.
        case .dashboard(let shown)?: if shown.shows(the: next) { return }
        default: break
        }
        paths[tab]?.append(.dashboard(next))
    }

    /// Goes to a folder, back to it when the user came from there. A nil ID is the root.
    public func openFolder(_ id: String?, title: String, in tab: AppTab) {
        let place = paths[tab]?.lastIndex {
            if case .folder(let folder) = $0 { folder.id == id } else { false }
        }
        if let place {
            paths[tab]?.removeSubrange((place + 1)...)
        } else if id == nil, let first = first(of: tab), case .explore(let root) = first {
            // The start of Explore has the root folder already, and all others are below it.
            paths[tab] = [first, .folder(root)]
        } else {
            paths[tab]?.append(.folder(FolderScreen(id: id, title: title, api: api)))
        }
    }

    public func openSearch(in tab: AppTab) {
        if case .search? = paths[tab]?.last { return }
        paths[tab]?.append(.search(SearchScreen(api: api)))
    }

    /// Does nothing while the last change of the same dashboard is on its way.
    public func setFavorite(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        let change = Change(type: type, id: id)
        guard changing.insert(change).inserted else { return }
        favoriteNotSaved = nil
        Task {
            do throws(APIError) {
                let saved = try await api.setFavorite(isFavorite, type, id: id)
                for screen in paths.values.joined() { screen.favoriteChanged(saved, type, id: id) }
            } catch {
                favoriteNotSaved = error
            }
            changing.remove(change)
        }
    }

    public func dismissFavoriteNotSaved() { favoriteNotSaved = nil }

    /// The user's home dashboard or permissions may have changed since the app asked last.
    func show(_ bootstrap: Bootstrap) {
        access = ExploreAccess(bootstrap)
        dashboards = bootstrap.access(to: .dashboards)
        homeDashboard = HomeDashboard(bootstrap)
        cameras.stills.isAllowed = access.cameras.live != .hidden
        let before = board.state.access
        board.show(StateAccess(bootstrap))
        guard before != board.state.access else { return }
        switch (first(of: .home), firstOfHome()) {
        case (.state?, .state), (.cameras?, .cameras): break
        case (_, let next): paths[.home] = [next]
        }
    }
}

extension StateAccess {
    init(_ bootstrap: Bootstrap) {
        let access = ExploreAccess(bootstrap)
        self.init(
            hasDevices: access.canSee(.devices), hasAlerts: access.canSee(.alerts),
            canChangeAlerts: access.canChangeAlerts, email: bootstrap.account.email)
    }
}

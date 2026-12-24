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
    public var savedQueries: SavedQueryStore { source.saved }

    /// The IDs of the alerts that an action is changing.
    public var changingAlerts: Set<String> { Set(alertChanges.keys) }
    /// How an action ended whose alert is no longer on any screen.
    public internal(set) var alertResult: AlertResult?

    /// By the ID of the alert.
    var alertChanges: [String: Task<Void, Never>] = [:]
    var paths: [AppTab: [Screen]]
    @ObservationIgnored private var home: Home
    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored let source: ExploreSource
    @ObservationIgnored private var changing: [Change: Task<Void, Never>] = [:]

    init(api: DashboardsAPI, source: ExploreSource, home: Home, access: ExploreAccess) {
        self.api = api
        self.source = source
        self.home = home
        self.access = access
        paths = [
            .dashboards: [.folder(FolderScreen(id: nil, title: "", api: api))],
            .devices: [.list(ListScreen(.devices, text: ExploreQuery(.devices).text, source: source))],
            .observe: [.observe],
        ]
        paths[.home] = [first(home)]
    }

    /// Nil for a tab that is not built yet.
    public func first(of tab: AppTab) -> Screen? { paths[tab]?.first }

    /// The screens after the first one. The last one is on top.
    public func path(of tab: AppTab) -> [Screen] { Array(paths[tab, default: []].dropFirst()) }

    /// The user went back.
    public func setPath(_ path: [Screen], of tab: AppTab) {
        guard let first = first(of: tab) else { return }
        replace(tab, with: [first] + path)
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
        case .dashboard(let shown)?, .home(let shown)?: if shown.shows(the: next) { return }
        default: break
        }
        paths[tab]?.append(.dashboard(next))
    }

    /// Goes to a folder, back to it when the user came from there. A nil ID is the root.
    public func openFolder(_ id: String?, title: String, in tab: AppTab) {
        let place = paths[tab]?.lastIndex {
            if case .folder(let folder) = $0 { folder.id == id } else { false }
        }
        if let place, let path = paths[tab] {
            replace(tab, with: Array(path[...place]))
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
        guard changing[change] == nil else { return }
        favoriteNotSaved = nil
        changing[change] = Task {
            let answer: Result<Bool, APIError>
            do throws(APIError) {
                answer = .success(try await api.setFavorite(isFavorite, type, id: id))
            } catch {
                answer = .failure(error)
            }
            guard !Task.isCancelled else { return }
            changing[change] = nil
            switch answer {
            case .success(let saved):
                for screen in paths.values.joined() { screen.favoriteChanged(saved, type, id: id) }
            case .failure(let error): favoriteNotSaved = error
            }
        }
    }

    public func dismissFavoriteNotSaved() { favoriteNotSaved = nil }

    /// The user's home or permissions may have changed since the app asked last.
    func show(_ next: Home, _ access: ExploreAccess) {
        self.access = access
        guard next != home else { return }
        home = next
        replace(.home, with: [first(next)])
        // Nothing of the dashboards stays while the user may not see them.
        if case .noDashboards = next {
            replace(.dashboards, with: [.folder(FolderScreen(id: nil, title: "", api: api))])
        }
    }

    /// Stops what every screen is waiting for. Called when the user leaves the installation.
    func close() {
        for task in changing.values { task.cancel() }
        changing = [:]
        for task in alertChanges.values { task.cancel() }
        alertChanges = [:]
        for screen in paths.values.joined() { screen.close() }
    }

    /// The screens that are no longer in the path stop what they are waiting for.
    func replace(_ tab: AppTab, with path: [Screen]) {
        for screen in paths[tab, default: []] where !path.contains(screen) { screen.close() }
        paths[tab] = path
    }

    private func first(_ home: Home) -> Screen {
        switch home {
        case .dashboard(let id, let title):
            .home(DashboardScreen(.authored, id: id, title: title, folderID: nil, api: api))
        case .package(let id, let link):
            // Only the server knows whether the app can show it.
            .home(
                DashboardScreen(.package, id: id, title: link.title, folderID: nil, api: api) { [weak self] in
                    guard let self, self.home == home, let path = paths[.home] else { return }
                    replace(.home, with: [favorites(link)] + path.dropFirst())
                })
        case .favorites(let link): favorites(link)
        case .noDashboards(let reason): .noDashboards(reason)
        }
    }

    private func favorites(_ link: HomeLink?) -> Screen {
        .favorites(link, FolderScreen(id: nil, title: "", api: api))
    }
}

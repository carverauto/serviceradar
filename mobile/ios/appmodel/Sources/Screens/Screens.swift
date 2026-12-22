import Observation
import ServiceRadarCore
import ServiceRadarDashboards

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

    private var paths: [AppTab: [Screen]]
    @ObservationIgnored private var home: Home
    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private var changing: Set<Change> = []

    init(api: DashboardsAPI, home: Home) {
        self.api = api
        self.home = home
        paths = [
            .home: [Self.first(home, api)],
            .dashboards: [.folder(FolderScreen(id: nil, title: "", api: api))],
        ]
    }

    /// Nil for a tab that is not built yet.
    public func first(of tab: AppTab) -> Screen? { paths[tab]?.first }

    /// The screens after the first one. The last one is on top.
    public func path(of tab: AppTab) -> [Screen] { Array(paths[tab, default: []].dropFirst()) }

    /// The user went back.
    public func setPath(_ path: [Screen], of tab: AppTab) {
        if let first = first(of: tab) { paths[tab] = [first] + path }
    }

    /// Opens an authored dashboard. One that runs only in the browser has no screen.
    public func open(_ entry: DashboardEntry, in tab: AppTab) {
        guard entry.type == .authored else { return }
        // A second tap.
        if case .dashboard(let shown)? = paths[tab]?.last, shown.id == entry.id, shown.folderID == entry.folderID {
            return
        }
        paths[tab]?.append(
            .dashboard(DashboardScreen(id: entry.id, title: entry.title, folderID: entry.folderID, api: api)))
    }

    /// Goes to a folder, back to it when the user came from there. A nil ID is the root.
    public func openFolder(_ id: String?, title: String, in tab: AppTab) {
        let place = paths[tab]?.lastIndex {
            if case .folder(let folder) = $0 { folder.id == id } else { false }
        }
        if let place {
            paths[tab]?.removeSubrange((place + 1)...)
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

    /// The user's home may have changed since the app asked last.
    func show(_ next: Home) {
        guard next != home else { return }
        home = next
        paths[.home] = [Self.first(next, api)]
    }

    private static func first(_ home: Home, _ api: DashboardsAPI) -> Screen {
        switch home {
        case .dashboard(let id, let title): .home(DashboardScreen(id: id, title: title, folderID: nil, api: api))
        case .favorites(let link): .favorites(link, FolderScreen(id: nil, title: "", api: api))
        case .noDashboards(let reason): .noDashboards(reason)
        }
    }
}

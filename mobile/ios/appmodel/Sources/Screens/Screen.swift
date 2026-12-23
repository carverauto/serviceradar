import ServiceRadarCore
import ServiceRadarDashboards

/// A screen of a tab. It asks the server for nothing until the user sees it.
public enum Screen: Hashable, Sendable {
    /// Why there are no dashboards.
    case noDashboards(String)
    case folder(FolderScreen)
    case favorites(HomeLink?, FolderScreen)
    case search(SearchScreen)
    /// The user's home dashboard.
    case home(DashboardScreen)
    case dashboard(DashboardScreen)

    public var feature: Feature {
        switch self {
        case .noDashboards, .favorites, .home: .homeDashboard
        case .folder: .dashboardCatalog
        case .search: .dashboardSearch
        case .dashboard: .dashboardView
        }
    }

    /// The user changed a favorite, here or on another screen.
    @MainActor func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        switch self {
        case .noDashboards: break
        case .folder(let screen), .favorites(_, let screen): screen.favoriteChanged(isFavorite, type, id: id)
        case .search(let screen): screen.list.change { $0.with(favorite: isFavorite, type, id: id) }
        case .home(let screen), .dashboard(let screen): screen.favoriteChanged(isFavorite, type, id: id)
        }
    }

    /// The screen left its path and stops what it is waiting for.
    @MainActor func close() {
        switch self {
        case .noDashboards: break
        case .folder(let screen), .favorites(_, let screen): screen.close()
        case .search(let screen): screen.close()
        case .home(let screen), .dashboard(let screen): screen.close()
        }
    }
}

/// A screen with a state of its own. Two screens of one dashboard are different screens.
public protocol ScreenModel: AnyObject, Hashable, Sendable {}

extension ScreenModel {
    public static func == (left: Self, right: Self) -> Bool { left === right }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

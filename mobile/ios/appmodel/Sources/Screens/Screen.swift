import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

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
    case list(ListScreen)
    case device(DeviceScreen)
    case interfaces(InterfacesScreen)
    case interface(InterfaceScreen)
    case trace(TraceScreen)
    case record(RecordScreen)
    case alert(AlertScreen)
    /// The menu of the Observe tab.
    case observe
    case editor(EditorScreen)
    case result(ResultScreen)
    case savedQueries

    public var feature: Feature {
        switch self {
        case .noDashboards, .favorites, .home: .homeDashboard
        case .folder: .dashboardCatalog
        case .search: .dashboardSearch
        case .dashboard: .dashboardView
        case .list(let screen): screen.list.feature
        case .record(let screen): screen.list.feature
        case .device, .interfaces, .interface: .deviceDetail
        case .trace: .traces
        case .alert: .alertList
        case .observe, .editor, .result: .queryEditor
        case .savedQueries: .savedQueries
        }
    }

    /// The user changed a favorite, here or on another screen.
    @MainActor func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        switch self {
        case .noDashboards, .list, .device, .interfaces, .interface, .trace, .record, .alert, .observe, .editor,
            .result, .savedQueries:
            break
        case .folder(let screen), .favorites(_, let screen): screen.favoriteChanged(isFavorite, type, id: id)
        case .search(let screen): screen.list.change { $0.with(favorite: isFavorite, type, id: id) }
        case .home(let screen), .dashboard(let screen): screen.favoriteChanged(isFavorite, type, id: id)
        }
    }

    /// The screen left its path and stops what it is waiting for.
    @MainActor func close() {
        switch self {
        // These wait for nothing. The words of the editor are for every later one too.
        case .noDashboards, .record, .observe, .editor, .savedQueries: break
        case .folder(let screen), .favorites(_, let screen): screen.close()
        case .search(let screen): screen.close()
        case .home(let screen), .dashboard(let screen): screen.close()
        case .list(let screen): screen.close()
        case .device(let screen): screen.close()
        case .interfaces(let screen): screen.close()
        case .interface(let screen): screen.close()
        case .trace(let screen): screen.close()
        case .alert(let screen): screen.close()
        case .result(let screen): screen.close()
        }
    }
}

/// A screen with a state of its own. Two screens of one dashboard are different screens.
public protocol ScreenModel: AnyObject, Hashable, Sendable {}

extension ScreenModel {
    public static func == (left: Self, right: Self) -> Bool { left === right }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

extension ExploreList {
    fileprivate var feature: Feature {
        switch self {
        case .devices: .deviceList
        case .logs: .logs
        case .events: .events
        case .traces: .traces
        case .metrics: .metrics
        case .flows: .flows
        case .alerts: .alertList
        }
    }
}

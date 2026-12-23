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
    case cameras(CameraListScreen)
    case camera(CameraScreen)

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
        case .cameras: .cameraList
        case .camera: .cameraLive
        }
    }

    /// The user changed a favorite, here or on another screen.
    @MainActor func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        switch self {
        case .noDashboards, .list, .device, .interfaces, .interface, .trace, .record, .alert, .observe, .editor,
            .result, .savedQueries, .cameras, .camera:
            break
        case .folder(let screen), .favorites(_, let screen): screen.favoriteChanged(isFavorite, type, id: id)
        case .search(let screen): screen.list.change { $0.with(favorite: isFavorite, type, id: id) }
        case .home(let screen), .dashboard(let screen): screen.favoriteChanged(isFavorite, type, id: id)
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

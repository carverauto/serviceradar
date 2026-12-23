import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// A screen of a tab. It asks the server for nothing until the user sees it.
public enum Screen: Hashable, Sendable {
    /// What is wrong now, and what happened in the last hours.
    case state(StateBoard)
    case alerts(AlertsScreen)
    /// The start of Explore, with the favorites of the root folder.
    case explore(FolderScreen)
    case folder(FolderScreen)
    case search(SearchScreen)
    case dashboard(DashboardScreen)
    /// The start of the tab Devices.
    case devices(DevicesScreen)
    case list(ListScreen)
    case device(DeviceScreen)
    case ports(PortsScreen)
    case interface(InterfaceScreen)
    case trace(TraceScreen)
    case record(RecordScreen)
    case alert(AlertScreen)
    case editor(EditorScreen)
    case result(ResultScreen)
    case savedQueries
    case cameras(CameraListScreen)
    case camera(CameraScreen)

    public var feature: Feature {
        switch self {
        case .state: .homeState
        case .alerts: .alertOverview
        case .explore: .homeDashboard
        case .folder: .dashboardCatalog
        case .search: .dashboardSearch
        case .dashboard: .dashboardView
        case .list(let screen): screen.list.feature
        case .record(let screen): screen.list.feature
        case .devices: .deviceList
        case .device, .ports, .interface: .deviceDetail
        case .trace: .traces
        case .alert: .alertList
        case .editor, .result: .queryEditor
        case .savedQueries: .savedQueries
        case .cameras: .cameraList
        case .camera: .cameraLive
        }
    }

    /// Both are the page of one device, alert or camera.
    @MainActor func shows(sameAs other: Screen) -> Bool {
        switch (self, other) {
        case (.device(let one), .device(let two)): one.uid == two.uid
        case (.alert(let one), .alert(let two)): one.id == two.id
        case (.camera(let one), .camera(let two)): one.id == two.id
        default: self == other
        }
    }

    /// The user changed a favorite, here or on another screen.
    @MainActor func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        switch self {
        case .state, .alerts, .devices, .list, .device, .ports, .interface, .trace, .record, .alert, .editor,
            .result, .savedQueries, .cameras, .camera:
            break
        case .folder(let screen), .explore(let screen): screen.favoriteChanged(isFavorite, type, id: id)
        case .search(let screen): screen.list.change { $0.with(favorite: isFavorite, type, id: id) }
        case .dashboard(let screen): screen.favoriteChanged(isFavorite, type, id: id)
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

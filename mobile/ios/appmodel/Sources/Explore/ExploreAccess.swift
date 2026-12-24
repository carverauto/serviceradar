import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// Which devices, observability data and alerts the user may see. The server still decides on each request.
public struct ExploreAccess: Equatable, Sendable {
    private let permissions: Set<String>
    private let devices: Access
    private let flows: Access
    /// Also when this installation cannot show them live. Recordings alone are not enough.
    public let canSeeCameras: Bool

    public init(_ bootstrap: Bootstrap) {
        permissions = bootstrap.permissions
        devices = bootstrap.access(to: .devices)
        flows = bootstrap.access(to: .flows)
        canSeeCameras = !bootstrap.features.contains {
            $0.id == "camera_live_view" && $0.reason == "permission_required"
        }
    }

    public func access(to list: ExploreList) -> Access {
        switch list {
        case .devices: devices
        case .flows: flows
        case .logs, .events, .traces, .metrics, .alerts:
            permissions.contains("observability.\(list.rawValue).view") ? .available : .hidden
        }
    }

    public func canSee(_ list: ExploreList) -> Bool { access(to: list) == .available }

    public var canChangeAlerts: Bool { permissions.contains("observability.alerts.manage") }

    /// Whether a link leads to something the user may see.
    public func canOpen(_ link: MapLink) -> Bool {
        switch link {
        case .device: canSee(.devices)
        case .alert: canSee(.alerts)
        case .dashboard: true
        }
    }
}

/// An entry of the menu that the Observe tab starts with.
public enum ObserveItem: Hashable, Sendable {
    case list(ExploreList)
    case query
    case savedQueries

    public var title: String {
        switch self {
        case .list(let list): list.title
        case .query: "SRQL query"
        case .savedQueries: "Saved queries"
        }
    }

    /// The entries, without what the user may not see.
    public static func menu(for access: ExploreAccess) -> [ObserveItem] {
        lists(for: access).map(ObserveItem.list) + [.query, .savedQueries]
    }

    static func lists(for access: ExploreAccess) -> [ExploreList] {
        [.alerts, .logs, .events, .traces, .metrics, .flows].filter { access.access(to: $0) != .hidden }
    }
}

import ServiceRadarCore

/// An area of the installation that a permission or a missing part can close.
public enum Area: String, Sendable {
    case dashboards
    case devices
    case flows
    case cameras

    fileprivate var name: String {
        switch self {
        case .dashboards: "Dashboards"
        case .devices: "Devices"
        case .flows: "Flows"
        case .cameras: "Cameras"
        }
    }
}

public enum Access: Equatable, Sendable {
    case available
    /// The user has no permission, or the installation has no store for it. The app does not mention the area.
    case hidden
    /// The user may use it, but this installation does not offer it. Says why.
    case unavailable(String)
}

extension Bootstrap {
    public func access(to area: Area) -> Access {
        let feature = features.first { $0.id == area.rawValue }
        if let feature, feature.available { return .available }
        return switch feature?.reason {
        // The installation keeps nothing of the second kind, which the user cannot change.
        case "permission_required", "starrocks_required": .hidden
        default: .unavailable("\(area.name) are not available on this installation.")
        }
    }
}

public enum AppTab: CaseIterable, Identifiable, Sendable {
    case home
    case alerts
    case devices
    case cameras
    /// Dashboards, logs, queries and everything else.
    case explore

    public var id: Self { self }

    public var title: String {
        switch self {
        case .home: "Home"
        case .alerts: "Alerts"
        case .devices: "Devices"
        case .cameras: "Cameras"
        case .explore: "Explore"
        }
    }

    /// The tabs to show, in order.
    public static func visible(for bootstrap: Bootstrap) -> [AppTab] {
        let access = ExploreAccess(bootstrap)
        return allCases.filter { tab in
            switch tab {
            case .home: true
            case .alerts: access.access(to: .alerts) != .hidden
            case .devices: bootstrap.access(to: .devices) != .hidden
            case .cameras: bootstrap.access(to: .cameras) != .hidden
            // It says itself why it cannot open a part.
            case .explore:
                bootstrap.access(to: .dashboards) != .hidden || !ObserveItem.lists(for: access).isEmpty
            }
        }
    }
}

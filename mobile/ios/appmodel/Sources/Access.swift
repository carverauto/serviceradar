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
    /// The user has no permission. The app does not mention the area.
    case hidden
    /// The user may use it, but this installation does not offer it. Says why.
    case unavailable(String)
}

extension Bootstrap {
    public func access(to area: Area) -> Access {
        let feature = features.first { $0.id == area.rawValue }
        if let feature, feature.available { return .available }
        return switch feature?.reason {
        case "permission_required": .hidden
        case "starrocks_required": .unavailable("\(area.name) need StarRocks on this installation.")
        default: .unavailable("\(area.name) are not available on this installation.")
        }
    }
}

public enum AppTab: CaseIterable, Identifiable, Sendable {
    case home
    case dashboards
    case devices
    case observe
    case cameras

    public var id: Self { self }

    public var title: String {
        switch self {
        case .home: "Home"
        case .dashboards: "Dashboards"
        case .devices: "Devices"
        case .observe: "Observe"
        case .cameras: "Cameras"
        }
    }

    /// What the tab starts with. Nil while the app has nothing to show there.
    public var feature: Feature? {
        switch self {
        case .home: .homeDashboard
        case .dashboards: .dashboardCatalog
        case .devices: .deviceList
        case .observe: .queryEditor
        case .cameras: .cameraList
        }
    }

    /// The tabs to show, in order.
    public static func visible(for bootstrap: Bootstrap) -> [AppTab] {
        allCases.filter { tab in
            switch tab {
            case .home: true
            case .dashboards: bootstrap.access(to: .dashboards) != .hidden
            case .devices: bootstrap.access(to: .devices) != .hidden
            // The menu says itself why it cannot open a part.
            case .observe: !ObserveItem.lists(for: ExploreAccess(bootstrap)).isEmpty
            case .cameras: bootstrap.access(to: .cameras) != .hidden
            }
        }
    }
}

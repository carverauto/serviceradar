import ServiceRadarCore
import ServiceRadarDashboards

/// The dashboard that the user chose as home on the server. Explore begins with it.
public struct HomeDashboard: Equatable, Sendable {
    public let type: DashboardType
    public let id: String
    public let title: String

    /// Nil when the user has none, or may not see it.
    init?(_ bootstrap: Bootstrap) {
        guard bootstrap.access(to: .dashboards) == .available,
            case .object(let fields)? = bootstrap.homeDashboard
        else { return nil }
        func text(_ name: String) -> String? {
            if case .string(let text)? = fields[name] { text } else { nil }
        }
        guard let id = text("id") else { return nil }
        switch text("type") {
        case "authored": type = .authored
        // Only the server knows whether the app can show it, and its screen leads to the browser.
        case "package": type = .package
        default: return nil
        }
        self.id = id
        title = text("title").flatMap { $0.isEmpty ? nil : $0 } ?? "Home dashboard"
    }
}

import ServiceRadarCore

/// What the Home tab starts with.
public enum Home: Equatable, Sendable {
    /// The dashboard the user chose as home.
    case dashboard(id: String, title: String)
    /// The same for a package. The link opens it when the app cannot show it.
    case package(id: String, HomeLink)
    /// The favorites, below a link to the user's home dashboard when that runs only in the browser.
    case favorites(HomeLink?)
    /// Says why.
    case noDashboards(String)

    init(_ bootstrap: Bootstrap) {
        switch bootstrap.access(to: .dashboards) {
        case .available: self = Self.chosen(bootstrap.homeDashboard) ?? .favorites(nil)
        case .unavailable(let reason): self = .noDashboards(reason)
        case .hidden:
            self = .noDashboards("Your account may not see dashboards. Ask an administrator for access.")
        }
    }

    private static func chosen(_ dashboard: JSONValue?) -> Self? {
        guard case .object(let fields)? = dashboard else { return nil }
        func text(_ name: String) -> String? {
            if case .string(let text)? = fields[name] { text } else { nil }
        }
        guard let id = text("id") else { return nil }
        let title = text("title") ?? ""
        return switch text("type") {
        case "authored": .dashboard(id: id, title: title)
        case "package": text("path").map { .package(id: id, HomeLink(title: title, webPath: $0)) }
        default: nil
        }
    }
}

/// A dashboard that opens in the browser.
public struct HomeLink: Hashable, Sendable {
    public let title: String
    /// `InstallationAddress.pageURL` makes it an address.
    public let webPath: String
}

/// What a user can do with the app. The raw values are the IDs in `mobile/features.json`.
public enum Feature: String, CaseIterable, Sendable {
    case manageInstallations = "installations.manage"
    case scanInstallation = "installations.scan"
    case browserSignIn = "signin.browser"
    case sessionEnd = "session.end"
    case homeDashboard = "home.dashboard"
    case dashboardCatalog = "dashboards.catalog"
    case dashboardSearch = "dashboards.search"
    case dashboardFavorite = "dashboards.favorite"
    case dashboardView = "dashboards.view"
    case dashboardPanels = "dashboards.panels"
    case dashboardVariables = "dashboards.variables"
    case packageDashboardLink = "dashboards.package_link"
    case copyDashboardLink = "dashboards.copy_link"
    case dashboardMap = "dashboards.map"
    case appLock = "app.lock"

    /// Unfinished features. A store build does not offer them.
    public static let unreleased: Set<Feature> = [.scanInstallation, .copyDashboardLink]
}

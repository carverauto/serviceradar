/// What a user can do with the app. The raw values are the IDs in `mobile/features.json`.
public enum Feature: String, CaseIterable, Sendable {
    case manageInstallations = "installations.manage"
    case browserSignIn = "signin.browser"
    case sessionEnd = "session.end"
    case homeState = "home.state"
    case homeLastHours = "home.last_hours"
    case homeDashboard = "home.dashboard"
    case dashboardCatalog = "dashboards.catalog"
    case dashboardSearch = "dashboards.search"
    case dashboardFavorite = "dashboards.favorite"
    case dashboardView = "dashboards.view"
    case dashboardPanels = "dashboards.panels"
    case dashboardVariables = "dashboards.variables"
    case packageDashboardLink = "dashboards.package_link"
    case dashboardMap = "dashboards.map"
    case appLock = "app.lock"
    case about = "app.about"
    case deviceList = "devices.list"
    case deviceDetail = "devices.detail"
    case logs = "observe.logs"
    case events = "observe.events"
    case traces = "observe.traces"
    case metrics = "observe.metrics"
    case flows = "observe.flows"
    case queryEditor = "observe.query"
    case savedQueries = "observe.saved_queries"
    case alertList = "alerts.list"
    case alertActions = "alerts.actions"
    case alertOverview = "alerts.overview"
    case alertTimeline = "alerts.timeline"
    case cameraList = "cameras.browse"
    case cameraLive = "cameras.live"
    case cameraRecordings = "cameras.recordings"

    /// Unfinished features. A store build does not offer them.
    public static let unreleased: Set<Feature> = [
        .about, .homeState, .homeLastHours, .alertOverview, .alertTimeline, .cameraList, .cameraLive, .cameraRecordings,
    ]
}

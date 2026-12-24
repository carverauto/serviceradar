import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// An authored dashboard as it is shown in a folder, or a package that has a mobile view.
@MainActor @Observable
public final class DashboardScreen: ScreenModel {
    public let type: DashboardType
    public let id: String
    public let folderID: String?
    public private(set) var title: String
    /// Nil until it is known.
    public private(set) var isFavorite: Bool?
    /// Nil until the definition is here. Another one when somebody changed the dashboard.
    public private(set) var open: OpenDashboard?
    /// Why the definition is not here.
    public private(set) var failure: APIError?

    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private let onMissing: @MainActor () -> Void
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    /// Calls `onMissing` when the server has no such dashboard for the app.
    init(
        _ type: DashboardType, id: String, title: String, folderID: String?, api: DashboardsAPI,
        onMissing: @escaping @MainActor () -> Void = {}
    ) {
        self.type = type
        self.id = id
        self.title = title
        self.folderID = folderID
        self.api = api
        self.onMissing = onMissing
    }

    /// Where the browser shows all of a package. Nil for a dashboard that the app shows completely.
    public var fullDashboard: String? {
        type == .package ? open?.dashboard.webPath ?? "/dashboards/\(id)" : nil
    }

    /// Asks for the definition, unless it is here or on its way.
    public func load() {
        if open == nil { ask() }
    }

    private func ask() {
        guard request == nil, !isClosed else { return }
        failure = nil
        // Goes on when the user is on another screen for a moment.
        request = Task {
            let answer: Result<Dashboard, APIError>
            do throws(APIError) {
                answer = .success(try await api.dashboard(id, type: type, folder: folderID))
            } catch {
                answer = .failure(error)
            }
            guard !Task.isCancelled else { return }
            request = nil
            switch answer {
            case .success(let dashboard): show(dashboard)
            case .failure(let error):
                // What is on the screen stays when the server cannot be asked about it.
                if open == nil || error == .notFound {
                    open?.close()
                    open = nil
                    failure = error
                }
                if error == .notFound { onMissing() }
            }
        }
    }

    func close() {
        isClosed = true
        request?.cancel()
        request = nil
        open?.close()
    }

    private func show(_ dashboard: Dashboard) {
        title = dashboard.title
        isFavorite = dashboard.isFavorite
        // Loading the panels of the same definition again would not bring a missing one back.
        if let open, open.dashboard.hasSameContent(as: dashboard) { return }
        open?.close()
        open = OpenDashboard(dashboard, api: api) { [weak self] in self?.ask() }
    }

    func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        if type == self.type, id == self.id { self.isFavorite = isFavorite }
    }

    func shows(the other: DashboardScreen) -> Bool {
        type == other.type && id == other.id && folderID == other.folderID
    }
}

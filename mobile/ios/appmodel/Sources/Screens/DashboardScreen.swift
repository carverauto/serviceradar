import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// An authored dashboard as it is shown in a folder.
@MainActor @Observable
public final class DashboardScreen: ScreenModel {
    public let id: String
    public let folderID: String?
    public private(set) var title: String
    /// Nil until it is known.
    public private(set) var isFavorite: Bool?
    /// Nil until the definition is here.
    public private(set) var open: OpenDashboard?
    /// Why the definition is not here.
    public private(set) var failure: APIError?

    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private var request: Task<Void, Never>?

    init(id: String, title: String, folderID: String?, api: DashboardsAPI) {
        self.id = id
        self.title = title
        self.folderID = folderID
        self.api = api
    }

    /// Asks for the definition, unless it is here or on its way.
    public func load() {
        guard request == nil, open == nil else { return }
        failure = nil
        // Goes on when the user is on another screen for a moment.
        request = Task {
            do throws(APIError) {
                let dashboard = try await api.dashboard(id, folder: folderID)
                title = dashboard.title
                isFavorite = dashboard.isFavorite
                open = OpenDashboard(dashboard, api: api)
            } catch {
                failure = error
            }
            request = nil
        }
    }

    func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        if type == .authored, id == self.id { self.isFavorite = isFavorite }
    }
}

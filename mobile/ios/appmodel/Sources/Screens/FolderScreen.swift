import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// What a folder holds. The root has no ID and no title.
@MainActor @Observable
public final class FolderScreen: ScreenModel {
    public let id: String?
    public let title: String
    public let list = PagedList<FolderPage>()

    @ObservationIgnored private let api: DashboardsAPI
    /// Also after `close`, so that nothing loads any more.
    @ObservationIgnored private var isOpen = false

    init(id: String?, title: String, api: DashboardsAPI) {
        self.id = id
        self.title = title
        self.api = api
    }

    /// Called whenever the user sees the screen. Only the first call does something.
    public func load() async {
        guard !isOpen else { return }
        isOpen = true
        let (id, api) = (id, api)
        await list.open { page async throws(APIError) in try await api.folder(id, page: page ?? 0) }
    }

    func close() {
        isOpen = true
        list.close()
    }

    func favoriteChanged(_ isFavorite: Bool, _ type: DashboardType, id: String) {
        list.change { $0.with(favorite: isFavorite, type, id: id) }
        // Only the server knows where a new favorite goes. A user who is further down stays there.
        if isFavorite, self.id == nil, list.pages.count == 1 { Task { await list.refresh() } }
    }
}

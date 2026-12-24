import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards

@MainActor @Observable
public final class SearchScreen: ScreenModel {
    public let list = PagedList<SearchPage>()
    /// What the user typed. A search starts when they stop for a moment.
    public var text = "" { didSet { search() } }
    /// What the list is about. Empty before the first search.
    public private(set) var query = ""

    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private var pause: Task<Void, Never>?

    init(api: DashboardsAPI) { self.api = api }

    func close() {
        pause?.cancel()
        list.close()
    }

    private func search() {
        pause?.cancel()
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != query else { return }
        guard !next.isEmpty else {
            query = ""
            return list.clear()
        }
        let api = api
        pause = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            query = next
            await list.open { page async throws(APIError) in try await api.search(next, page: page ?? 0) }
        }
    }
}

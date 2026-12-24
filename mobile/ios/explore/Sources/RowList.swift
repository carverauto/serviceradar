import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// The rows of one query, page by page.
@MainActor @Observable
public final class RowList {
    /// The most rows that the app asks for at once.
    public nonisolated static let mostRows = 500
    /// A list ends here, because the phone keeps all of its rows.
    nonisolated static let mostKept = 10_000

    public let results: PagedList<SRQLResult>
    /// What the rows are the answer to.
    public private(set) var text = ""

    @ObservationIgnored private let api: SRQLAPI
    @ObservationIgnored private let time: ScreenTime
    @ObservationIgnored private var askedAt: ContinuousClock.Instant?
    @ObservationIgnored private var isClosed = false

    public init(api: SRQLAPI, time: ScreenTime = .system, now: @escaping @Sendable () -> Date = { Date() }) {
        self.api = api
        self.time = time
        results = PagedList(now: now)
    }

    /// Why the last request failed.
    public var failure: APIError? { if case .failed(let error) = results.phase { error } else { nil } }

    /// Why there are no more rows. Nil when these are all, or when the user can scroll on.
    public var cutNote: String? {
        if let limit = SRQLText.limit(text) {
            return limit > Self.mostRows && loaded >= Self.mostRows ? "Showing the first \(Self.mostRows) rows." : nil
        }
        return loaded >= Self.mostKept ? "Showing the first 10,000 rows." : nil
    }

    private var loaded: Int { results.pages.reduce(0) { $0 + $1.rows.count } }

    /// Shows the rows of another query. One that says itself how many rows it wants gives one page,
    /// because the server would count them again for each page.
    public func open(_ text: String, pageSize: Int) async {
        guard !isClosed else { return }
        self.text = text
        askedAt = time.now()
        let limit = SRQLText.limit(text)
        let api = api
        await results.open { [weak self] cursor async throws(APIError) in
            let page = try await api.query(
                text, limit: limit.map { min($0, Self.mostRows) } ?? pageSize, cursor: cursor)
            let before = cursor == nil ? 0 : await self?.loaded ?? 0
            return limit == nil && before + page.rows.count < Self.mostKept ? page : page.asLastPage()
        }
    }

    /// Stops the request that is under way, and every later one. The rows stay.
    public func close() {
        isClosed = true
        results.close()
    }

    public func refresh() async {
        askedAt = time.now()
        await results.refresh()
    }

    public func retry() async {
        askedAt = time.now()
        await results.retry()
    }

    /// Loads the first page again when it is a minute old. With more pages the user would lose their
    /// place.
    public func refreshIfDue() {
        guard results.pages.count == 1, results.phase != .loadingFirst, results.phase != .loadingMore, let askedAt,
            time.now() >= askedAt + refreshPause(after: failure)
        else { return }
        Task { await refresh() }
    }

    /// Changes the rows that are here, for example after the user changed what one is about.
    public func change(_ edit: (SRQLRow) -> SRQLRow) { results.change { $0.mapRows(edit) } }
}

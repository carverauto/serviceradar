import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// What the screens of one installation ask, and the time they go by.
@MainActor final class ExploreSource {
    let srql: SRQLAPI
    let alerts: AlertsAPI
    let saved: SavedQueryStore
    let time: ScreenTime
    let now: @Sendable () -> Date
    /// Asked for when the user first writes a query, and once more by each editor until it is here.
    let catalog: Part<SRQLCatalog>

    init(
        client: APIClient, saved: SavedQueryStore, time: ScreenTime, now: @escaping @Sendable () -> Date,
        onSessionEnded: @escaping @Sendable () -> Void
    ) {
        let requests = Requests(client: client, onSessionEnded: onSessionEnded)
        srql = SRQLAPI(client: client, onSessionEnded: onSessionEnded)
        alerts = AlertsAPI(requests)
        self.saved = saved
        self.time = time
        self.now = now
        catalog = Part(time: time) { () async throws(APIError) in try await SRQLCatalog.load(requests) }
    }

    /// A list without a query yet.
    func rowList() -> RowList { RowList(api: srql, time: time, now: now) }

    /// A section with the rows of a query.
    func part(_ query: PartQuery) -> Part<[SRQLRow]> { Part(time: time, load(query)) }

    /// The same for a query that goes on with the time.
    func part(_ query: @escaping @Sendable (Date) -> PartQuery) -> Part<[SRQLRow]> {
        let (srql, now) = (srql, now)
        return Part(time: time) { () async throws(APIError) in
            let query = query(now())
            let rows = try await srql.query(query.text, limit: query.limit).rows
            return rows.isEmpty ? nil : rows
        }
    }

    /// Gives nil when the query has no rows.
    func load(_ query: PartQuery) -> Part<[SRQLRow]>.Load {
        let srql = srql
        return { () async throws(APIError) in
            let rows = try await srql.query(query.text, limit: query.limit).rows
            return rows.isEmpty ? nil : rows
        }
    }

    /// The one row of a query, which must be there.
    func row(_ query: PartQuery) -> Part<SRQLRow> {
        let load = load(query)
        return Part(time: time) { () async throws(APIError) in
            guard let row = try await load()?.first else { throw .notFound }
            return row
        }
    }
}

import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// A log, an event, a metric or a flow, all from its row.
public final class RecordScreen: ScreenModel {
    public let list: ExploreList
    public let row: SRQLRow

    init(_ list: ExploreList, row: SRQLRow) {
        self.list = list
        self.row = row
    }
}

/// A trace with its spans.
@MainActor @Observable
public final class TraceScreen: ScreenModel {
    public struct Answer: Equatable, Sendable {
        let summary: SRQLRow?
        let spans: [SRQLRow]
        let hasMore: Bool
    }

    public let id: String
    /// Empty when the trace is not stored any more.
    public let trace: Part<Answer>

    /// `summary` is the row of the trace when the user comes from one.
    init(_ id: String, summary: SRQLRow?, source: ExploreSource) {
        self.id = id
        let srql = source.srql
        trace = Part(time: source.time) { () async throws(APIError) in
            var row = summary
            if row == nil {
                let query = PartQuery.trace(id)
                row = try await srql.query(query.text, limit: query.limit).rows.first
            }
            let query = PartQuery.spans(of: id, near: row)
            let spans = try await srql.query(query.text, limit: query.limit)
            guard row != nil || !spans.rows.isEmpty else { return nil }
            return Answer(summary: row, spans: spans.rows, hasMore: spans.next != nil)
        }
    }

    public func view(_ context: RowContext) -> TraceView? {
        trace.value.map { TraceView(summary: $0.summary, spans: $0.spans, hasMore: $0.hasMore, context) }
    }

    /// The page of the trace. `InstallationAddress.pageURL` makes it an address.
    public var webPath: String? { webPagePath("/observability/traces", id) }

    /// The query for the logs of the trace.
    public var logs: String {
        var query = ExploreQuery(.logs, scope: .trace(id))
        query.setTime(.last7Days)
        return query.text
    }
}

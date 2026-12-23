import ServiceRadarCore
import ServiceRadarDashboards

/// The spans of a trace, in the order they started.
public struct TraceView: Equatable, Sendable {
    /// The trace as a whole. Nil when only its spans are stored.
    public let summary: RowView?
    public let spans: [RowView]
    /// Why the list ends here.
    public let note: String?

    public init(summary: SRQLRow?, spans rows: [SRQLRow], hasMore: Bool, _ context: RowContext) {
        self.summary = summary.map { Self.whole($0, context) }
        note = hasMore ? "Showing the first \(rows.count) spans." : nil
        let start = rows.compactMap { $0.integer("start_time_unix_nano") }.min()
        let end = rows.compactMap { $0.integer("end_time_unix_nano") }.max()
        spans = rows.map { Self.span($0, start, end, context) }
    }

    private static func whole(_ row: SRQLRow, _ context: RowContext) -> RowView {
        var view = ExploreList.traces.view(of: row, context)
        var fields = FieldList(row, context)
        fields.add("Time", time: "timestamp")
        fields.add("Service", field: "root_service_name")
        fields.add("Duration", row.number("duration_ms").map(durationText))
        fields.add("Spans", field: "span_count")
        fields.add("Errors", field: "error_count")
        fields.add("Status", field: "status_message")
        fields.add("Trace ID", field: "trace_id")
        view.fields = fields.fields
        return view
    }

    private static func span(_ row: SRQLRow, _ first: Int64?, _ last: Int64?, _ context: RowContext) -> RowView {
        let start = row.integer("start_time_unix_nano")
        let end = row.integer("end_time_unix_nano")
        let length = start.flatMap { start in end.flatMap { $0 < start ? nil : distance(start, $0) } }
        var view = RowView(
            row.first("name", "span_id"),
            [
                row.text("service_name"),
                length.map { durationText(milliseconds: $0 / 1e6) },
            ], mark: row.integer("status_code") == 2 ? Mark(.critical, "Error") : nil)
        if let first, let last, let start, let end, last > first, end >= start {
            func place(_ time: Int64) -> Double { distance(first, time) / distance(first, last) }
            view.bar = .init(start: place(start), end: place(end))
        }
        var fields = FieldList(row, context)
        fields.add("Span", field: "span_id")
        fields.add("Parent span", field: "parent_span_id")
        fields.add("Kind", field: "kind")
        fields.add("Status", field: "status_message")
        fields.add("Attributes", field: "attributes")
        view.fields = fields.fields
        return view
    }
}

/// From one time in nanoseconds to a later one. A `Double` cannot hold these times, but it can hold how far they are
/// apart, which is too much for an `Int64` when a clock was wrong.
private func distance(_ from: Int64, _ to: Int64) -> Double { Double(UInt64(bitPattern: to &- from)) }

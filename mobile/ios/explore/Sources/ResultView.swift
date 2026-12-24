import ServiceRadarCore
import ServiceRadarDashboards

/// The answer to any query: its rows as a table shows them, and a chart when they are values over time.
public struct ResultView: Sendable {
    public let chart: LineChart?
    public let rows: [ExploreRow]

    public init(_ pages: [SRQLResult], text: String, _ context: RowContext) {
        let columns = pages.first?.columns ?? []
        let table = RowPages(
            key: { _ in nil },
            view: { row, context in
                // One object for each row, whose fields say more than its JSON.
                if columns.count == 1, case .object(let fields)? = row[columns[0]] {
                    return Self.view(fields, columns: fields.keys.sorted(), context)
                }
                return Self.view(row, columns: columns, context)
            })
        rows = table.rows(pages, context)
        chart = SRQLText.hasBuckets(text) ? LineChart(buckets: pages.flatMap(\.rows), context.formats) : nil
    }

    private static func view(_ row: SRQLRow, columns: [String], _ context: RowContext) -> RowView {
        // An object can be empty.
        if columns.isEmpty { return RowView(title: noValue) }
        // Without a type, only what looks like a time is one. A year alone does not.
        return RowView(
            columns.map { name in
                let value = row[name] ?? .null
                let isTime = if case .string(let text) = value { text.contains("T") } else { false }
                return .init(label: name, value: value.cellText(isTime ? .datetime : .string, context.formats))
            })
    }
}

import Foundation
import ServiceRadarCore

/// One entry of a list, a table or a bar chart.
public struct RowView: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public let label: String
        public let value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    /// A bar between two places, from 0 at the left to 1 at the right.
    public struct Bar: Equatable, Sendable {
        public let start: Double
        public let end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    public let title: String
    public var detail: String?
    public var value: String?
    public var status: Severity?
    public var bar: Bar?
    /// Everything there is to say about the row. Empty when the row shows it already.
    public var fields: [Field] = []

    /// A longer list shows this many rows until the user asks for all.
    public static let first = 10
    /// A phone has no room for more columns next to the first. The others are in the fields.
    static let detailColumns = 2

    public init(
        title: String, detail: String? = nil, value: String? = nil, status: Severity? = nil, bar: Bar? = nil
    ) {
        self.title = title
        self.detail = detail
        self.value = value
        self.status = status
        self.bar = bar
    }

    /// A row of a table.
    public init(_ all: [Field]) {
        let shown = all.dropFirst().prefix(Self.detailColumns).map { "\($0.label): \($0.value)" }
        self.init(title: all.first?.value ?? "", detail: shown.isEmpty ? nil : shown.joined(separator: ", "))
        if all.count > 1 + Self.detailColumns { fields = all }
    }
}

extension StatusListData {
    var rowViews: [RowView] {
        items.map { RowView(title: $0.label, detail: $0.detail, value: $0.statusText, status: $0.status) }
    }
}

extension CategoriesData {
    /// Bars start at 0, and the longest one ends at the edge.
    var rowViews: [RowView] {
        let values = items.compactMap(\.value) + [0]
        let (low, high) = (values.min() ?? 0, values.max() ?? 0)
        // Halves, because the difference of two large numbers can be too large for a Double.
        func position(_ value: Double) -> Double {
            low == high ? 0 : min(max((value / 2 - low / 2) / (high / 2 - low / 2), 0), 1)
        }
        return items.map { item in
            RowView(
                title: item.label, value: item.value == nil ? item.text : withUnit(item.text, unit),
                status: item.severity,
                bar: item.value.map { RowView.Bar(start: position(min($0, 0)), end: position(max($0, 0))) })
        }
    }

    /// What a screen reader says before the bars, or nil when there is no bar.
    var summary: String? {
        let values = items.compactMap(\.value)
        guard let lowest = values.min(), let highest = values.max() else { return nil }
        let texts = [lowest, highest].map { withUnit(numberText($0), unit) }
        return "Bar chart. Lowest \(texts[0]), highest \(texts[1])."
    }
}

extension TableData {
    func rowViews(_ formats: Formats) -> [RowView] {
        rows.map { cells in
            RowView(zip(columns, cells).map { .init(label: $0.label, value: $1.cellText($0.type, formats)) })
        }
    }
}

extension PivotData {
    func rowViews(_ formats: Formats) -> [RowView] {
        rows.map { row in
            let cells = zip(columns, row.cells).map {
                RowView.Field(label: $0, value: $1.cellText(.string, formats))
            }
            return RowView([RowView.Field(label: rowLabel, value: row.label)] + cells)
        }
    }
}

extension JSONValue {
    /// What a table shows for the value.
    public func cellText(_ type: TableData.Column.ValueType, _ formats: Formats) -> String {
        switch self {
        case .null, .string(""): "-"
        case .bool(let value): value ? "Yes" : "No"
        case .integer(let value): "\(value)"
        case .number(let value): "\(value)"
        case .string(let value): type == .datetime ? formats.dateTime(value) : value
        case .array, .object: json
        }
    }

    /// As text, with the names of each object in alphabetical order.
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "-"
    }
}

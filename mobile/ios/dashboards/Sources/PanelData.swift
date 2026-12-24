import Foundation
import ServiceRadarCore

/// What a panel shows. The server has already applied bindings, units and thresholds, and
/// `text` is always the formatted value.
public enum PanelData: Equatable, Sendable {
    case value(ValueData)
    case gauge(GaugeData)
    case availability(AvailabilityData)
    case series(SeriesData)
    case categories(CategoriesData)
    case statusList(StatusListData)
    case table(TableData)
    case pivot(PivotData)
    case map(MapData)
    /// A kind that is newer than this app.
    case unsupported(kind: String)
}

extension PanelData: Decodable {
    private enum CodingKeys: CodingKey { case kind }

    public init(from decoder: any Decoder) throws {
        let kind = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
        self =
            switch kind {
            case "value": .value(try ValueData(from: decoder))
            case "gauge": .gauge(try GaugeData(from: decoder))
            case "availability": .availability(try AvailabilityData(from: decoder))
            case "series": .series(try SeriesData(from: decoder))
            case "categories": .categories(try CategoriesData(from: decoder))
            case "status_list": .statusList(try StatusListData(from: decoder))
            case "table": .table(try TableData(from: decoder))
            case "pivot": .pivot(try PivotData(from: decoder))
            case "map": .map(try MapData(from: decoder))
            default: .unsupported(kind: kind)
            }
    }
}

public enum Severity: String, OpenEnum {
    case ok, warning, critical, unknown
    public static let fallback = Self.unknown
}

/// On the wire `[time, value]`. A nil value is a gap in the line.
public struct SeriesPoint: Decodable, Equatable, Sendable {
    public let time: Date
    public let value: Double?

    public init(time: Date, value: Double?) {
        self.time = time
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        time = try pair.decode(Date.self)
        value = try pair.decode(Double?.self)
    }
}

public struct ValueData: Decodable, Equatable, Sendable {
    public let value: Double?
    public let text: String
    public let unit: String?
    public let label: String?
    public let severity: Severity?
    /// Nil when the panel shows no trend.
    public var trend: [SeriesPoint]? { points?.wrappedValue }

    private let points: LenientList<SeriesPoint>?

    private enum CodingKeys: String, CodingKey {
        case value, text, unit, label, severity
        case points = "trend"
    }
}

/// Where `value` lies from `low` to `high`, from 0 to 1. Nil when they span nothing or `value` is
/// no number.
func fractionBetween(_ value: Double, _ low: Double, _ high: Double) -> Double? {
    guard low < high, !value.isNaN else { return nil }
    let span = high - low
    // Halves, because the difference of two large numbers can be too large for a Double.
    let fraction = span.isFinite ? (value - low) / span : (value / 2 - low / 2) / (high / 2 - low / 2)
    return min(max(fraction, 0), 1)
}

public struct GaugeData: Decodable, Equatable, Sendable {
    public let value: Double?
    public let min: Double
    public let max: Double
    public let text: String
    public let unit: String?
    public let label: String?
    public let severity: Severity?

    /// How full the gauge is, from 0 to 1. Nil when there is nothing to draw.
    public var fraction: Double? {
        value.flatMap { fractionBetween($0, min, max) }
    }

    /// The values that the percentage comes from. Nil when the panel shows no trend.
    public var trend: [SeriesPoint]? { points?.wrappedValue }

    private let points: LenientList<SeriesPoint>?

    private enum CodingKeys: String, CodingKey {
        case value, min, max, text, unit, label, severity
        case points = "trend"
    }
}

public struct AvailabilityData: Decodable, Equatable, Sendable {
    /// From 0 to 1.
    public let ratio: Double?
    /// Not always whole: the server can measure parts of a total.
    public let available: Double?
    public let total: Double?
    public let text: String
    public let label: String?
    public let severity: Severity?
    /// The values that the percentage comes from. Nil when the panel shows no trend.
    public var trend: [SeriesPoint]? { points?.wrappedValue }

    private let points: LenientList<SeriesPoint>?

    private enum CodingKeys: String, CodingKey {
        case ratio, available, total, text, label, severity
        case points = "trend"
    }
}

public struct SeriesData: Decodable, Equatable, Sendable {
    public enum Style: String, OpenEnum {
        case line, area
        public static let fallback = Self.line
    }

    public struct Series: Decodable, Equatable, Sendable {
        public let name: String
        @LenientList public var points: [SeriesPoint]
    }

    public let style: Style
    public let unit: String?
    @LenientList public var series: [Series]
    /// The server left out the rest.
    public let truncated: Bool
}

public struct CategoriesData: Decodable, Equatable, Sendable {
    public struct Item: Decodable, Equatable, Sendable {
        public let label: String
        public let value: Double?
        public let text: String
        public let severity: Severity?
    }

    public let unit: String?
    @LenientList public var items: [Item]
    public let truncated: Bool
}

public struct StatusListData: Decodable, Equatable, Sendable {
    public struct Item: Decodable, Equatable, Sendable {
        public let label: String
        public let status: Severity?
        public let statusText: String
        public let detail: String?
    }

    @LenientList public var items: [Item]
    public let truncated: Bool
}

/// Every row has one cell for each column.
public struct TableData: Decodable, Equatable, Sendable {
    public struct Column: Decodable, Equatable, Sendable {
        public enum ValueType: String, OpenEnum {
            case string, number, boolean, datetime, object, array
            public static let fallback = Self.string
        }

        public let key: String
        public let label: String
        public let type: ValueType
    }

    public let columns: [Column]
    public let rows: [[JSONValue]]
    public let truncated: Bool

    private enum CodingKeys: CodingKey { case columns, rows, truncated }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let columns = try container.decode([Column].self, forKey: .columns)
        self.columns = columns
        rows = try container.decode(LenientList<[JSONValue]>.self, forKey: .rows)
            .wrappedValue.filter { $0.count == columns.count }
        truncated = try container.decode(Bool.self, forKey: .truncated)
    }
}

/// Every row has one cell for each column.
public struct PivotData: Decodable, Equatable, Sendable {
    public struct Row: Decodable, Equatable, Sendable {
        public let label: String
        public let cells: [JSONValue]
    }

    public let rowLabel: String
    public let columns: [String]
    public let rows: [Row]
    public let truncated: Bool

    private enum CodingKeys: CodingKey { case rowLabel, columns, rows, truncated }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let columns = try container.decode([String].self, forKey: .columns)
        self.columns = columns
        rowLabel = try container.decode(String.self, forKey: .rowLabel)
        rows = try container.decode(LenientList<Row>.self, forKey: .rows)
            .wrappedValue.filter { $0.cells.count == columns.count }
        truncated = try container.decode(Bool.self, forKey: .truncated)
    }
}

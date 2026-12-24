import Foundation

/// Lines over time, ready to be drawn.
public struct LineChart: Equatable, Sendable {
    /// A place in the chart: `x` from 0 at the left to 1 at the right, `y` from 0 at the bottom to 1
    /// at the top.
    public struct Spot: Equatable, Sendable {
        public let x: Double
        public let y: Double
    }

    public struct Line: Equatable, Sendable {
        public let name: String
        /// Its place among the chart colors. Nil for the quiet color that all other lines share,
        /// because a color never stands for two lines.
        public let color: Int?
        /// The parts between its gaps. A part can be a single spot.
        public let parts: [[Spot]]
        public let latest: String
    }

    public struct Tick: Equatable, Sendable {
        public let y: Double
        public let text: String
    }

    /// So many lines have a color of their own.
    public static let colors = 6

    public let isArea: Bool
    public let unit: String?
    public let lines: [Line]
    public let ticks: [Tick]
    /// Where a filled area starts, from 0 at the bottom to 1 at the top.
    public let zero: Double
    public let start: String
    public let end: String
    /// What a screen reader says.
    public let description: String

    /// Nil when there is no value to draw.
    init?(_ data: SeriesData, _ formats: Formats) {
        self.init(
            data.series.map { ($0.name, $0.points) }, unit: data.unit, isArea: data.style == .area,
            kind: data.style == .area ? "Area chart" : "Line chart", formats)
    }

    /// Lines that this app has put together itself.
    public init?(lines: [(name: String, points: [SeriesPoint])], unit: String?, _ formats: Formats) {
        self.init(lines, unit: unit, isArea: false, kind: "Line chart", formats)
    }

    init?(trend points: [SeriesPoint], unit: String?, _ formats: Formats) {
        self.init([("", points)], unit: unit, isArea: false, kind: "Trend", formats)
    }

    private init?(
        _ drawn: [(name: String, points: [SeriesPoint])], unit: String?, isArea: Bool, kind: String,
        _ formats: Formats
    ) {
        // A value that is no finite number has no place on the axis, so it is a gap.
        let series: [(name: String, points: [SeriesPoint])] = drawn.map { line in
            let points = line.points.map { point in
                SeriesPoint(time: point.time, value: point.value.flatMap { $0.isFinite ? $0 : nil })
            }
            return (name: line.name, points: points)
        }
        let times = series.flatMap { $0.points.map(\.time) }
        let values = series.flatMap { $0.points.compactMap(\.value) }
        guard let start = times.min(), let end = times.max(), !values.isEmpty else { return nil }
        let length = end.timeIntervalSince(start)
        let axis = ValueAxis(values, fromZero: isArea)

        self.isArea = isArea
        self.unit = unit
        lines = series.enumerated().map { index, line in
            var parts: [[Spot]] = [[]]
            for point in line.points {
                if let value = point.value {
                    // A chart of one moment has it in the middle.
                    let x = length == 0 ? 0.5 : point.time.timeIntervalSince(start) / length
                    parts[parts.count - 1].append(Spot(x: x, y: axis.position(value)))
                } else {
                    parts.append([])
                }
            }
            return Line(
                name: line.name, color: index < Self.colors ? index : nil, parts: parts.filter { !$0.isEmpty },
                latest: line.points.last { $0.value != nil }?.value.map { withUnit(numberText($0), unit) } ?? noData)
        }
        ticks = axis.ticks.map { Tick(y: axis.position($0), text: numberText($0)) }
        zero = axis.position(0)
        (self.start, self.end) = formats.ends(start, end)
        let ends = "\(kind) from \(self.start) to \(self.end)."
        description = ([ends] + series.map { Self.describe($0.name, $0.points, unit) }).joined(separator: " ")
    }

    private static func describe(_ name: String, _ points: [SeriesPoint], _ unit: String?) -> String {
        let prefix = name.isEmpty ? "" : "\(name): "
        let values = points.compactMap(\.value)
        guard let latest = values.last, let lowest = values.min(), let highest = values.max() else {
            return "\(prefix)\(noData)."
        }
        let texts = [latest, lowest, highest].map { withUnit(numberText($0), unit) }
        return "\(prefix)latest \(texts[0]), lowest \(texts[1]), highest \(texts[2])."
    }
}

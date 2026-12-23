import Foundation

/// The measurement of an alert over time, with its limit.
public struct LimitDrawing: Equatable, Sendable {
    public struct GridLine: Equatable, Sendable {
        public let value: Double
        public let place: Double
    }

    public let window: TimeWindow
    public let grid: [GridLine]
    public let line: MeasuredLine
    public let limitPlace: Double?
    /// When the value went beyond the limit, if it has been there since.
    public let beyondSince: Date?
    /// It was beyond the limit from the first value on, so nobody knows since when.
    public let isBeyondFromStart: Bool
    private let samples: [Sample]
    private let limit: Limit?

    /// Nil without a value.
    public init?(_ samples: [Sample], limit: Limit?, now: Date) {
        let known = samples.filter { $0.value?.isFinite ?? false && $0.at <= now }.sorted { $0.at < $1.at }
        let all = known.compactMap(\.value) + (limit.map { [$0.value] } ?? [])
        guard let first = known.first, let low = all.min(), let high = all.max() else { return nil }
        let window = TimeWindow(start: first.at, now: now)
        let lines = Self.roundValues(low, high)
        let range = lines[0]...lines[lines.count - 1]
        func place(_ value: Double) -> Double {
            1 - (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        }
        self.window = window
        self.samples = known
        self.limit = limit
        grid = lines.map { GridLine(value: $0, place: place($0)) }
        line = MeasuredLine(samples.sorted { $0.at < $1.at }, window, range: range, limit: limit)
        limitPlace = limit.map { place($0.value) }
        let beyond = limit.map { limit in known.reversed().prefix { limit.isBeyond($0.value ?? limit.value) } }
        beyondSince = beyond?.last?.at
        isBeyondFromStart = beyond?.count == known.count
    }

    /// Two to five round values around all of them.
    private static func roundValues(_ low: Double, _ high: Double) -> [Double] {
        let span = high > low ? high - low : max(1, abs(high) * 0.2)
        let power = pow(10, (log10(span / 3)).rounded(.down))
        let step = [1, 2, 5, 10].map { $0 * power }.first { $0 >= span / 3 } ?? 10 * power
        let from = (low / step).rounded(.down)
        let to = max(from + 1, (high / step).rounded(.up))
        return stride(from: from, through: to, by: 1).map { $0 * step }
    }

    /// "Limit 85%"
    public func limitText(_ value: (Double) -> String) -> String? { limit.map { "Limit \(value($0.value))" } }

    /// `isNow` when the last value is the one of now.
    public func sentence(isNow: Bool = true, value: (Double) -> String, time: (Date) -> String) -> String {
        guard let sample = samples.last, let last = sample.value else { return "" }
        let start = "\(isNow ? "Now" : "At \(time(sample.at))") \(value(last))"
        guard let limit else { return "\(start)." }
        let side = "\(limit.side == .above ? "above" : "below") the limit of \(value(limit.value))"
        guard let beyondSince else { return "\(start), not \(side)." }
        return "\(start), \(side) since \(time(beyondSince))\(isBeyondFromStart ? " or longer" : "")."
    }
}

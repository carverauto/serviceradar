import Foundation

/// One measurement. Without a value there was no answer, and the line has a gap.
public struct Sample: Equatable, Sendable {
    public let at: Date
    public let value: Double?

    public init(at: Date, value: Double?) {
        self.at = at
        self.value = value
    }
}

/// A limit of an alert.
public struct Limit: Equatable, Sendable {
    public enum Side: Equatable, Sendable {
        /// Values over it are a fault, such as a full disk.
        case above
        /// Values under it are a fault, such as a low battery.
        case below
    }

    public let value: Double
    public let side: Side

    public init(_ value: Double, _ side: Side = .above) {
        self.value = value
        self.side = side
    }

    func isBeyond(_ value: Double) -> Bool { side == .above ? value > self.value : value < self.value }
}

/// A point of a drawing, as parts of its width and of its height from the top.
public struct Place: Equatable, Sendable {
    public let x: Double
    public let y: Double
}

/// A line in parts: a gap divides it, and so does each crossing of the limit.
public struct MeasuredLine: Equatable, Sendable {
    public struct Run: Equatable, Sendable {
        public let places: [Place]
        /// Beyond the limit. It is drawn thicker and in amber.
        public let isBeyond: Bool
    }

    public let runs: [Run]
    /// The last value, when it is at the end of the time.
    public let last: Place?

    /// `range` is the lowest and the highest value of the drawing.
    init(_ samples: [Sample], _ window: TimeWindow, range: ClosedRange<Double>, limit: Limit?) {
        func place(_ at: Date, _ value: Double) -> Place {
            let part = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            return Place(x: window.place(at), y: 1 - min(1, max(0, part)))
        }
        var runs: [Run] = []
        var places: [Place] = []
        var before: (at: Date, value: Double)?
        func isBeyond(_ value: Double) -> Bool { limit?.isBeyond(value) ?? false }
        func end(_ isBeyond: Bool) {
            if !places.isEmpty { runs.append(Run(places: places, isBeyond: isBeyond)) }
            places = []
        }
        for sample in samples where sample.at >= window.start && sample.at <= window.now {
            guard let value = sample.value, value.isFinite else {
                if let before { end(isBeyond(before.value)) }
                before = nil
                continue
            }
            if let last = before, let limit, isBeyond(last.value) != isBeyond(value) {
                let part = (limit.value - last.value) / (value - last.value)
                let crossing = place(last.at + part * sample.at.timeIntervalSince(last.at), limit.value)
                places.append(crossing)
                end(isBeyond(last.value))
                places.append(crossing)
            }
            places.append(place(sample.at, value))
            before = (sample.at, value)
        }
        if let before { end(isBeyond(before.value)) }
        self.runs = runs
        last = before == nil ? nil : runs.last?.places.last
    }

    /// A small line without an axis. The limit is part of its range.
    public init(small samples: [Sample], limit: Limit?) {
        let values = samples.compactMap(\.value).filter(\.isFinite)
        let start = samples.first?.at ?? .distantPast
        let window = TimeWindow(start: start, now: samples.last?.at ?? start)
        self.init(samples, window, range: Self.smallRange(values, limit), limit: limit)
    }

    /// The height of the limit in a small line.
    public static func limitPlace(small samples: [Sample], limit: Limit) -> Double {
        let range = smallRange(samples.compactMap(\.value).filter(\.isFinite), limit)
        return 1 - (limit.value - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    private static func smallRange(_ values: [Double], _ limit: Limit?) -> ClosedRange<Double> {
        let all = values + (limit.map { [$0.value] } ?? [])
        let (low, high) = (all.min() ?? 0, all.max() ?? 1)
        // A steady value is a line in the middle.
        let space = high > low ? (high - low) * 0.06 : max(1, abs(high) * 0.1)
        return low - space...high + space
    }
}

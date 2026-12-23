import Foundation

/// Values over time above zero, with round lines to read them by.
public struct ValueChart: Equatable, Sendable {
    public struct GridLine: Equatable, Sendable {
        public let value: Double
        /// From the top.
        public let place: Double
    }

    public let window: TimeWindow
    /// From the lowest to the highest, without zero.
    public let grid: [GridLine]
    public let line: MeasuredLine
    private let top: Double

    /// Nil without a value. `bucket` is the shortest time between two samples. `whole` is the highest value that there
    /// can be, such as 100%. It is the top when the values come more than half way.
    public init?(_ samples: [Sample], in window: TimeWindow, bucket: TimeInterval, whole: Double? = nil) {
        let known = samples.filter { $0.value?.isFinite ?? false && $0.at >= window.start && $0.at <= window.now }
            .sorted { $0.at < $1.at }
        guard let high = known.compactMap(\.value).max() else { return nil }
        let top = whole.flatMap { high > $0 / 2 ? max($0, high) : nil } ?? (high > 0 ? high * 1.1 : 1)
        let size = Self.lineSize(top)
        self.window = window
        self.top = top
        grid = stride(from: 1, through: (top / size).rounded(.down), by: 1).map {
            GridLine(value: $0 * size, place: 1 - $0 * size / top)
        }
        let step = Self.step(of: known, bucket: bucket)
        var parts: [Sample] = []
        for sample in known {
            if let last = parts.last, sample.at.timeIntervalSince(last.at) > 2.5 * step {
                parts.append(Sample(at: last.at + step / 2, value: nil))
            }
            parts.append(sample)
        }
        line = MeasuredLine(parts, window, range: 0...top, limit: nil)
    }

    /// How far apart the samples usually are, in the order of their times. Some checks run less often than once in a
    /// bucket.
    public static func step(of samples: [Sample], bucket: TimeInterval) -> TimeInterval {
        let distances = zip(samples, samples.dropFirst()).map { $1.at.timeIntervalSince($0.at) }.sorted()
        return distances.isEmpty ? bucket : max(bucket, distances[distances.count / 2])
    }

    /// The smallest round step that gives three lines at most.
    private static func lineSize(_ top: Double) -> Double {
        let power = pow(10, log10(top / 3).rounded(.down))
        return [1, 2, 5, 10].map { $0 * power }.first { top / $0 <= 3 } ?? 10 * power
    }

    public func place(_ sample: Sample) -> Place {
        Place(x: window.place(sample.at), y: 1 - min(1, max(0, (sample.value ?? 0) / top)))
    }
}

/// The replies of a device until the last one, and the time since.
public struct LastReplies: Equatable, Sendable {
    public let chart: ValueChart
    public let last: Sample

    /// Nil without a reply.
    public init?(_ samples: [Sample], in window: TimeWindow) {
        guard let last = samples.filter({ $0.value != nil }).max(by: { $0.at < $1.at }),
            let chart = ValueChart(samples, in: window, bucket: 60)
        else { return nil }
        self.chart = chart
        self.last = last
    }

    public func sentence(value: (Double) -> String, time: (Date) -> String) -> String {
        "The last reply took \(value(last.value ?? 0)) at \(time(last.at)). No reply since then."
    }
}

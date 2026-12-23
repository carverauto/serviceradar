import Foundation

/// One measure of an alert. A measure without data has no lane at all.
public struct ScoreLane: Equatable, Sendable {
    public enum Values: Equatable, Sendable {
        /// Reply times. They stop at `lastReply` when the device does not answer any more.
        case replies([Sample], lastReply: Date?)
        /// Devices that went offline, which add up.
        case failures([FailureStep])
        case amounts([Sample])
        /// Counts, each for the time from its start to that of the next.
        case counts([FailureStep], every: TimeInterval)
    }

    public let name: String
    /// What it is now, such as "none for 17 min" or "12 of 31".
    public let value: String
    /// Written in red.
    public let isFault: Bool
    /// What it was before the failure, such as "410".
    public let before: String?
    public let values: Values

    public init(name: String, value: String, isFault: Bool = false, before: String? = nil, values: Values) {
        self.name = name
        self.value = value
        self.isFault = isFault
        self.before = before
        self.values = values
    }

    var sentence: String { before.map { "\(name): \($0), then \(value)." } ?? "\(name): \(value)." }
}

/// The measures of an alert below each other on one axis of time.
public struct TimeScore: Equatable, Sendable {
    public struct CountBar: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let height: Double
        public let isAfterFailure: Bool
    }

    public enum Shape: Equatable, Sendable {
        /// `end` is where the last reply was, when none came after it.
        case line([MeasuredLine.Run], end: Place?)
        case steps([Place])
        case area([MeasuredLine.Run])
        case bars([CountBar])
    }

    public struct Lane: Equatable, Sendable {
        public let lane: ScoreLane
        public let shape: Shape
        public let height: Double
    }

    /// Something that happened earlier, such as "power lost".
    public struct Earlier: Equatable, Sendable {
        public let at: Date
        public let what: String

        public init(at: Date, what: String) {
            self.at = at
            self.what = what
        }
    }

    /// There is room for no more.
    public static let mostLanes = 4
    /// A bar of full height stands for at least so many.
    public static let highCount = 5

    public let lanes: [Lane]
    public let window: TimeWindow
    public let failedAt: Date
    public let earlier: Earlier?

    /// Nil when no lane has data.
    public init?(_ lanes: [ScoreLane], from start: Date, failedAt: Date, earlier: Earlier? = nil, now: Date) {
        let window = TimeWindow(start: min(start, failedAt), now: now)
        let drawn = lanes.compactMap { lane in
            Self.shape(lane.values, window, failedAt).map { shape, height in
                Lane(lane: lane, shape: shape, height: height)
            }
        }
        if drawn.isEmpty { return nil }
        self.lanes = Array(drawn.prefix(Self.mostLanes))
        self.window = window
        self.failedAt = failedAt
        self.earlier = earlier.flatMap { $0.at > window.start && $0.at < failedAt ? $0 : nil }
    }

    private static func shape(
        _ values: ScoreLane.Values, _ window: TimeWindow, _ failedAt: Date
    ) -> (Shape, height: Double)? {
        switch values {
        case .replies(let samples, let lastReply):
            guard let line = line(samples, window) else { return nil }
            return (.line(line.runs, end: lastReply == nil ? nil : line.runs.last?.places.last), 34)
        case .failures(let steps):
            let steps = steps.filter { $0.count > 0 }.sorted { $0.at < $1.at }
            let total = Double(steps.reduce(0) { $0 + $1.count })
            guard let first = steps.first else { return nil }
            var failed = 0
            var places = [Place(x: 0, y: 1), Place(x: window.place(first.at), y: 1)]
            for step in steps {
                let x = window.place(step.at)
                places.append(Place(x: x, y: 1 - Double(failed) / total))
                failed += step.count
                places.append(Place(x: x, y: 1 - Double(failed) / total))
            }
            return (.steps(places + [Place(x: 1, y: 0)]), 40)
        case .amounts(let samples):
            return line(samples, window).map { (.area($0.runs), 44) }
        case .counts(let steps, let length):
            let steps = steps.filter { $0.at + length > window.start && $0.at < window.now }
            // Nothing counted is an answer too: the lane is empty then.
            guard !steps.isEmpty else { return nil }
            let most = Double(max(highCount, steps.map(\.count).max() ?? 0))
            let bars = steps.filter { $0.count > 0 }.map { step in
                CountBar(
                    start: window.place(step.at), end: window.place(step.at + length),
                    height: Double(step.count) / most, isAfterFailure: step.at + length > failedAt)
            }
            return (.bars(bars), 30)
        }
    }

    /// From zero to a little above the highest value.
    private static func line(_ samples: [Sample], _ window: TimeWindow) -> MeasuredLine? {
        let samples = samples.filter { $0.at >= window.start && $0.at <= window.now }.sorted { $0.at < $1.at }
        let values = samples.compactMap(\.value).filter(\.isFinite)
        guard let high = values.max() else { return nil }
        let top = high > 0 ? high * 1.15 : 1
        return MeasuredLine(samples, window, range: min(0, values.min() ?? 0)...top, limit: nil)
    }

    public func sentence(time: (Date) -> String) -> String {
        let before = earlier.map { "\(time($0.at)) \($0.what). " } ?? ""
        return "\(before)Since \(time(failedAt)): " + lanes.map(\.lane.sentence).joined(separator: " ")
    }
}

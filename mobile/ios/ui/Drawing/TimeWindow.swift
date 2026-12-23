import Foundation

/// The time that a drawing shows. It ends now, at the edge of the screen. Places on it are parts of the width.
public struct TimeWindow: Equatable, Sendable {
    public let start: Date
    public let now: Date

    public init(start: Date, now: Date) {
        self.start = start
        self.now = max(now, start + 1)
    }

    /// An outage with some time before it, so that the devices are seen answering first.
    init(outageFrom first: Date, now: Date) {
        let length = max(60, now.timeIntervalSince(first))
        self.init(start: first - 0.35 * length, now: first + length)
    }

    public func place(_ at: Date) -> Double {
        min(1, max(0, at.timeIntervalSince(start) / now.timeIntervalSince(start)))
    }

    /// Round times of the clock in the window, at most `limit` of them.
    public func ticks(atMost limit: Int, in zone: TimeZone) -> [Date] {
        let steps = [1, 5, 10, 15, 30, 60, 120, 360, 720, 1440].map { TimeInterval($0 * 60) }
        for step in steps {
            let found = ticks(every: step, in: zone)
            if found.count <= limit { return found }
        }
        return []
    }

    private func ticks(every step: TimeInterval, in zone: TimeZone) -> [Date] {
        // As the clock is set now. Before a change to summer time the times are an hour off, but still full hours.
        let offset = TimeInterval(zone.secondsFromGMT(for: now))
        let seconds = start.timeIntervalSince1970 + offset
        let first = (seconds / step).rounded(.up) * step - offset
        return stride(from: first, to: now.timeIntervalSince1970, by: step).map(Date.init(timeIntervalSince1970:))
    }
}

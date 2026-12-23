import Foundation

/// A day from midnight to midnight at the phone's place. It has 23 or 25 hours when the clocks change.
public struct RecordingDay: Equatable, Sendable {
    public let time: Range<Date>
    private let calendar: Calendar

    /// The day with a time in it.
    public init(containing time: Date, zone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.init(startingAt: time, calendar)
    }

    private init(startingAt time: Date, _ calendar: Calendar) {
        self.calendar = calendar
        let start = calendar.startOfDay(for: time)
        // Noon exists on every day, midnight does not.
        let noon = calendar.date(byAdding: .hour, value: 36, to: start) ?? start + 129_600
        self.time = start..<calendar.startOfDay(for: noon)
    }

    /// The time of this day on a clock. Twice on the day when the clocks go back, then the one nearer to `position`. Where
    /// they go forward, the first time after the hour that does not exist.
    public func time(hour: Int, minute: Int, near position: Date) -> Date {
        let clock = DateComponents(hour: hour, minute: minute)
        let found = [Calendar.RepeatedTimePolicy.first, .last].compactMap { policy in
            calendar.nextDate(
                after: time.lowerBound - 1, matching: clock, matchingPolicy: .nextTime, repeatedTimePolicy: policy)
        }
        .filter(time.contains)
        return found.min { abs($0.timeIntervalSince(position)) < abs($1.timeIntervalSince(position)) }
            ?? time.lowerBound
    }

    /// What a clock shows at a time.
    public func clock(at time: Date) -> (hour: Int, minute: Int) {
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return (parts.hour ?? 0, parts.minute ?? 0)
    }

    public var zone: TimeZone { calendar.timeZone }

    public var next: RecordingDay { RecordingDay(startingAt: time.upperBound, calendar) }
    public var previous: RecordingDay { RecordingDay(startingAt: time.lowerBound - 1, calendar) }
}

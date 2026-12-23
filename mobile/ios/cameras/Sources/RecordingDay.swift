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

    public var next: RecordingDay { RecordingDay(startingAt: time.upperBound, calendar) }
    public var previous: RecordingDay { RecordingDay(startingAt: time.lowerBound - 1, calendar) }
}

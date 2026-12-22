import Foundation

/// Writes times as people at the device's place and in its language do.
public struct Formats: Equatable, Sendable {
    private let time: Date.FormatStyle
    private let date: Date.FormatStyle
    private let dateTime: Date.FormatStyle

    public init(timeZone: TimeZone, locale: Locale) {
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        func style(_ date: Date.FormatStyle.DateStyle, _ time: Date.FormatStyle.TimeStyle) -> Date.FormatStyle {
            Date.FormatStyle(date: date, time: time, locale: locale, calendar: calendar, timeZone: timeZone)
        }
        time = style(.omitted, .shortened)
        date = style(.abbreviated, .omitted)
        dateTime = style(.abbreviated, .shortened)
    }

    func time(_ at: Date) -> String { at.formatted(time) }

    /// The ends of a time axis: times within a day, and dates over more than one.
    func ends(_ start: Date, _ end: Date) -> (String, String) {
        let style = end.timeIntervalSince(start) > 86400 ? date : time
        return (start.formatted(style), end.formatted(style))
    }

    /// Returns the text as it is when it is not a time.
    func dateTime(_ text: String) -> String { Date(serverText: text)?.formatted(dateTime) ?? text }
}

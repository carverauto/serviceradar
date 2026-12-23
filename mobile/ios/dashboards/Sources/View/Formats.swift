import Foundation

/// Writes times as people at the device's place and in its language do.
public struct Formats: Equatable, Sendable {
    private let time: Date.FormatStyle
    private let date: Date.FormatStyle
    private let dateTime: Date.FormatStyle
    private let day: Date.FormatStyle
    private let weekday: Date.FormatStyle
    private let second: Date.FormatStyle
    private let whole: IntegerFormatStyle<Int>
    private let calendar: Calendar

    public init(timeZone: TimeZone, locale: Locale) {
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        // The 24-hour clock has two digits, so that times below each other line up.
        let isWholeDay = [.zeroToTwentyThree, .oneToTwentyFour].contains(locale.hourCycle)
        func style(_ date: Date.FormatStyle.DateStyle, _ time: Date.FormatStyle.TimeStyle) -> Date.FormatStyle {
            let style = Date.FormatStyle(
                date: date, time: time, locale: locale, calendar: calendar, timeZone: timeZone)
            return isWholeDay && time != .omitted ? style.hour(.twoDigits(amPM: .abbreviated)) : style
        }
        time = style(.omitted, .shortened)
        date = style(.abbreviated, .omitted)
        dateTime = style(.abbreviated, .shortened)
        let plain = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        day = plain.day().month(.abbreviated)
        weekday = plain.weekday(.wide)
        second = style(.omitted, .standard)
        whole = .number.locale(locale)
        self.calendar = calendar
    }

    public func time(_ at: Date) -> String { at.formatted(time) }

    /// Only the time when it is less than a day from `now`, and only the day when it is longer ago.
    public func point(_ at: Date, now: Date) -> String { at.formatted(isNear(at, now) ? time : day) }

    /// With seconds, as lines of a log have it.
    public func second(_ at: Date, now: Date) -> String {
        isNear(at, now) ? at.formatted(second) : "\(at.formatted(day)), \(at.formatted(second))"
    }

    /// The time, with the day where it is needed, as in "Thursday 02:31" and "3 May, 12:20".
    public func moment(_ at: Date, now: Date) -> String {
        if calendar.isDate(at, inSameDayAs: now) { return time(at) }
        let isSoon = at > now && at.timeIntervalSince(now) < 6 * 86400
        return isSoon ? "\(at.formatted(weekday)) \(time(at))" : "\(at.formatted(day)), \(time(at))"
    }

    private func isNear(_ at: Date, _ now: Date) -> Bool { abs(at.timeIntervalSince(now)) < 86400 }

    /// "12,480"
    public func count(_ count: Int) -> String { count.formatted(whole) }

    /// The ends of a time axis: times within a day, and dates over more than one.
    func ends(_ start: Date, _ end: Date) -> (String, String) {
        let style = end.timeIntervalSince(start) > 86400 ? date : time
        return (start.formatted(style), end.formatted(style))
    }

    /// Returns the text as it is when it is not a time.
    public func dateTime(_ text: String) -> String { Date(serverText: text).map(dateTime) ?? text }

    public func dateTime(_ at: Date) -> String { at.formatted(dateTime) }
}

import Foundation

/// A day of recordings that runs down, with its end or now on top. Each row is an hour.
///
/// Beside the recorded time there is room for the words about a gap and for one picture an hour. Places are parts of an
/// hour from the top of the row.
public struct DayAxis: Equatable, Sendable {
    public struct Note: Equatable, Sendable {
        public let gap: RecordingGap
        public let place: Double
        /// The words above it have the same reason.
        public var isRepeated = false
    }

    public struct Picture: Equatable, Sendable {
        /// The middle of the picture is as near to it as the words leave room.
        public let time: Date
        public let place: Double
    }

    public struct Row: Equatable, Identifiable, Sendable {
        /// Shorter than an hour at the end of today.
        public let time: Range<Date>
        public let recorded: [Range<Date>]
        public let gaps: [Range<Date>]
        public fileprivate(set) var notes: [Note]
        public let picture: Picture?
        public var id: Date { time.lowerBound }

        /// In hours.
        public var length: Double { time.upperBound.timeIntervalSince(time.lowerBound) / 3600 }
        public func place(_ at: Date) -> Double { time.upperBound.timeIntervalSince(at) / 3600 }
    }

    /// How much of an hour the words about a gap and a picture take.
    public static let noteLength = 0.36
    public static let pictureLength = 0.64

    public let time: Range<Date>
    /// The newest first.
    public let rows: [Row]
    /// The newest first.
    public let gaps: [RecordingGap]

    public init(_ day: RecordingDay, _ recorded: RecordedTime, gaps: [RecordingGap], now: Date) {
        let start = day.time.lowerBound
        let end = max(min(now, day.time.upperBound), start + 60)
        time = start..<end
        var rows = Array(
            stride(from: start, to: end, by: 3600).map { hour in
                Self.row(hour..<min(hour + 3600, end), recorded, gaps)
            }.reversed())
        var last: String?
        for row in rows.indices {
            for note in rows[row].notes.indices {
                let reason = rows[row].notes[note].gap.reason
                rows[row].notes[note].isRepeated = reason != nil && reason == last
                last = reason
            }
        }
        self.rows = rows
        self.gaps = gaps.reversed()
    }

    private static func row(_ time: Range<Date>, _ recorded: RecordedTime, _ gaps: [RecordingGap]) -> Row {
        func parts(_ times: [Range<Date>]) -> [Range<Date>] {
            times.map { $0.clamped(to: time) }.filter { !$0.isEmpty }
        }
        let length = time.upperBound.timeIntervalSince(time.lowerBound) / 3600
        let noted = gaps.reversed().compactMap { gap -> (gap: RecordingGap, middle: Double)? in
            let middle = gap.start + gap.end.timeIntervalSince(gap.start) / 2
            return time.contains(middle) && length >= noteLength
                ? (gap, time.upperBound.timeIntervalSince(middle) / 3600) : nil
        }
        // The words can also stand a little above or below the middle of their gap, when a picture has room then.
        let shifts = noted.count == 1 ? [0.5, 0, 1] : [0.5]
        let choices = shifts.map { shift in Self.notes(noted, shift: shift, length) }
        let notes = choices.first { room($0, length) != nil } ?? choices[0]
        let picture = picture(time, length, notes, recorded)
        return Row(
            time: time, recorded: parts(recorded.parts), gaps: parts(gaps.map { $0.start..<$0.end }), notes: notes,
            picture: picture)
    }

    /// `shift` is how much of the words stands above the middle of the gap.
    private static func notes(_ gaps: [(gap: RecordingGap, middle: Double)], shift: Double, _ length: Double) -> [Note]
    {
        gaps.reduce(into: []) { notes, gap in
            let place = min(max(gap.middle - shift * noteLength, 0), length - noteLength)
            // A second gap close by has only its place on the line.
            if let last = notes.last, place < last.place + noteLength { return }
            notes.append(Note(gap: gap.gap, place: place))
        }
    }

    /// The largest room that the words leave. Nil when a picture is larger.
    private static func room(_ notes: [Note], _ length: Double) -> (Double, Double)? {
        let starts = [0] + notes.map { $0.place + noteLength }
        let ends = notes.map(\.place) + [length]
        let room = zip(starts, ends).max { $0.1 - $0.0 < $1.1 - $1.0 }
        return room.flatMap { $0.1 - $0.0 >= pictureLength - 0.001 ? $0 : nil }
    }

    /// In that room, of the middle of what was recorded there. Nil when that is nothing.
    private static func picture(
        _ time: Range<Date>, _ length: Double, _ notes: [Note], _ recorded: RecordedTime
    ) -> Picture? {
        guard let room = room(notes, length) else { return nil }
        let hours = (time.upperBound - room.1 * 3600)..<(time.upperBound - room.0 * 3600)
        let parts = recorded.parts.map { $0.clamped(to: hours) }
        guard
            let longest = parts.max(by: {
                $0.upperBound.timeIntervalSince($0.lowerBound) < $1.upperBound.timeIntervalSince($1.lowerBound)
            }), !longest.isEmpty
        else { return nil }
        let at = longest.lowerBound + longest.upperBound.timeIntervalSince(longest.lowerBound) / 2
        let middle = time.upperBound.timeIntervalSince(at) / 3600
        return Picture(time: at, place: min(max(middle - pictureLength / 2, room.0), room.1 - pictureLength))
    }

    /// `place` is in hours from the top.
    public func time(at place: Double) -> Date { max(time.upperBound - max(0, place) * 3600, time.lowerBound) }

    public func place(_ at: Date) -> Double { time.upperBound.timeIntervalSince(at) / 3600 }

    /// The row with a time in it.
    public func row(at time: Date) -> Row? { rows.first { $0.time.lowerBound <= time } }
}

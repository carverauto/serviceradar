import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI
import UIKit

/// The recordings of a day from the newest down to midnight. What was not recorded is hatched and says how long.
///
/// A tap goes to a time. A finger that stays moves along the day, and says before with `scrub` where it is.
struct DayTimeline: View {
    /// What a step of a screen reader moves.
    private static let step: TimeInterval = 600
    static let hour: CGFloat = 112

    /// Where the bar stands. The times of a 12-hour clock have more letters.
    private var bar: CGFloat { reading.formats.time(axis.time.lowerBound).count > 5 ? 96 : 78 }

    let axis: DayAxis
    let recorded: RecordedTime
    let pictures: DayPictures
    /// It is marked. Nil for the end of the day, where the live picture is.
    let time: Date?
    /// Gets nil at the end, also when the system takes the touch away.
    let scrub: (Date?) -> Void
    let jump: (Date) -> Void
    /// Scrolls to an hour.
    let showRow: (Date) -> Void
    @State private var sight = Sight()
    private var reading = Reading()

    /// The hours in sight. A change of them is no reason to draw anything again.
    @MainActor private final class Sight { var rows: [Date: Bool] = [:] }

    init(
        axis: DayAxis, recorded: RecordedTime, pictures: DayPictures, time: Date?, scrub: @escaping (Date?) -> Void,
        jump: @escaping (Date) -> Void, showRow: @escaping (Date) -> Void
    ) {
        self.axis = axis
        self.recorded = recorded
        self.pictures = pictures
        self.time = time
        self.scrub = scrub
        self.jump = jump
        self.showRow = showRow
    }

    var body: some View {
        // The times grow a little, as far as the hour has room for them.
        LazyVStack(spacing: 0) {
            ForEach(axis.rows) { row in
                HourRow(row: row, recorded: recorded, pictures: pictures, formats: reading.formats, bar: bar)
                    .onScrollVisibilityChange(threshold: 0.3) { sight.rows[row.id] = $0 }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        // The user went to a time that they cannot see, such as with the buttons.
        .onChange(of: time.flatMap(axis.row)?.id, initial: true) { _, row in
            if let row, sight.rows[row] != true { showRow(row) }
        }
        .overlay(alignment: .top) { mark }
        .contentShape(.rect)
        .onTapGesture { jump(at($0.y)) }
        .gesture(
            HoldAndMove { point in
                scrub(point.map { at($0.y) })
            } ended: {
                jump(at($0.y))
            }
        )
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue(Text(verbatim: time.map(reading.second) ?? ""))
        .accessibilityHint(spokenGaps)
        .accessibilityActions {
            ForEach(Array(axis.gaps.enumerated()), id: \.offset) { _, gap in
                Button(spoken(gap)) { jump(gap.start) }
            }
        }
        .accessibilityAdjustableAction { direction in
            let time = time ?? axis.time.upperBound
            jump(direction == .increment ? time + Self.step : time - Self.step)
        }
    }

    private var spokenGaps: String {
        let open = axis.gaps.first(where: \.isOpen).map { "Not recorded since \(reading.formats.time($0.start))." }
        let ended = axis.gaps.filter { !$0.isOpen }
        let longest = ended.max { $0.end.timeIntervalSince($0.start) < $1.end.timeIntervalSince($1.start) }
        let others = longest.map { gap in
            ended.count == 1 ? "\(spoken(gap))." : "\(ended.count) gaps. The longest: \(spoken(gap))."
        }
        return [open, others].compactMap(\.self).joined(separator: " ")
    }

    private func spoken(_ gap: RecordingGap) -> String {
        let time = "Not recorded for \(gap.length) from \(reading.formats.time(gap.start))"
        return [time, gap.reason].compactMap(\.self).joined(separator: ", ")
    }

    private func at(_ place: CGFloat) -> Date { axis.time(at: Double(place / Self.hour)) }

    /// Where the picture above is from.
    private var mark: some View {
        Palette.brand
            .frame(height: 3)
            .clipShape(.capsule)
            // A recorded time leaves the words beside the day alone.
            .frame(maxWidth: time == nil ? .infinity : 42)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, bar - 12)
            .offset(y: CGFloat(axis.place(time ?? axis.time.upperBound)) * Self.hour - 1.5)
            .allowsHitTesting(false)
    }
}

/// One hour of the day, or its part until now.
private struct HourRow: View {
    private static let barWidth: CGFloat = 16
    private static let picture = CGSize(width: 124, height: 70)

    let row: DayAxis.Row
    let recorded: RecordedTime
    let pictures: DayPictures
    let formats: Formats
    let bar: CGFloat
    @Environment(\.pageSide) private var side

    /// Where the words and the pictures begin.
    private var words: CGFloat { bar + 34 }

    var body: some View {
        let height = CGFloat(row.length) * DayTimeline.hour
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in draw(in: context) }
            ForEach(Array(row.notes.enumerated()), id: \.offset) { _, note in
                words(of: note)
                    .padding(.leading, words)
                    .padding(.trailing, side)
                    .frame(height: DayAxis.noteLength * DayTimeline.hour)
                    .offset(y: place(note.place))
            }
            if let picture = row.picture { still(picture) }
        }
        .frame(height: height)
        .overlay(alignment: .bottomLeading) { hours }
    }

    /// The hour stands on its line, between this row and the next.
    private var hours: some View {
        ZStack(alignment: .bottomLeading) {
            label(row.time.lowerBound, isFull: true).offset(y: 10)
            if row.length > 0.62 {
                label(row.time.lowerBound + 1800, isFull: false).offset(y: 10 - DayTimeline.hour / 2)
            }
        }
        .padding(.leading, side)
    }

    private func label(_ time: Date, isFull: Bool) -> some View {
        Text(formats.time(time))
            .font(isFull ? TypeScale.label.monospacedDigit() : TypeScale.detail.monospacedDigit())
            .foregroundStyle(isFull ? Palette.ink : Palette.muted)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: bar - side - 6, height: 20, alignment: .leading)
    }

    private func words(of note: DayAxis.Note) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Not recorded for \(note.gap.length)").font(TypeScale.label).foregroundStyle(Palette.ink)
            if let reason = note.isRepeated ? nil : note.gap.reason {
                Text(reason).font(TypeScale.detail).foregroundStyle(Palette.muted)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func still(_ picture: DayAxis.Picture) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Palette.subtle
                if let file = pictures.picture(at: picture.time, in: recorded) {
                    JPEGPicture(file: file, isFilling: true)
                }
            }
            .frame(width: Self.picture.width, height: Self.picture.height)
            .clipShape(.rect(cornerRadius: Radius.small))
            Text(formats.time(picture.time)).font(TypeScale.label.monospacedDigit()).foregroundStyle(Palette.ink)
        }
        .offset(x: words, y: place(picture.place))
        .onAppear { pictures.see(picture.time, in: recorded) }
        .onDisappear { pictures.leave(picture.time, in: recorded) }
    }

    private func place(_ hours: Double) -> CGFloat { CGFloat(hours) * DayTimeline.hour }

    private func draw(in context: GraphicsContext) {
        func column(_ time: Range<Date>) -> CGRect {
            let top = place(row.place(time.upperBound))
            // A short one can still be seen.
            return CGRect(
                x: bar, y: top, width: Self.barWidth, height: max(place(row.place(time.lowerBound)) - top, 1))
        }
        for gap in row.gaps { context.hatch(column(gap), Palette.outline) }
        for part in row.recorded { context.fill(Path(column(part)), with: .color(Palette.chart[0])) }
    }
}

/// A finger that stays for a moment, and then moves. Before that the page scrolls as ever.
private struct HoldAndMove: UIGestureRecognizerRepresentable {
    /// Gets nil at the end.
    let moved: (CGPoint?) -> Void
    let ended: (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.25
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        let point = context.converter.localLocation
        switch recognizer.state {
        case .began, .changed: moved(point)
        case .ended:
            moved(nil)
            ended(point)
        case .cancelled, .failed: moved(nil)
        default: break
        }
    }
}

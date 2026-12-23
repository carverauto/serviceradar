import ServiceRadarCameras
import ServiceRadarDesign
import SwiftUI

/// A whole day from left to right. What was recorded is a high bar, and a gap only a thin line.
///
/// A finger goes to a time when it leaves the timeline, and says before with `scrub` where it is.
struct RecordingTimeline: View {
    /// What a step of a screen reader moves.
    private static let step: TimeInterval = 600

    let day: RecordingDay
    let recorded: RecordedTime
    /// It is marked.
    let time: Date?
    /// Gets nil at the end, also when the system takes the touch away.
    let scrub: (Date?) -> Void
    let jump: (Date) -> Void
    @GestureState private var finger: Date? = nil
    private var reading = Reading()

    init(
        day: RecordingDay, recorded: RecordedTime, time: Date?, scrub: @escaping (Date?) -> Void,
        jump: @escaping (Date) -> Void
    ) {
        self.day = day
        self.recorded = recorded
        self.time = time
        self.scrub = scrub
        self.jump = jump
    }

    var body: some View {
        VStack(spacing: Spacing.xsmall) {
            GeometryReader { space in
                let width = space.size.width
                Canvas { context, size in draw(in: context, size) }
                    .contentShape(Rectangle())
                    .onTapGesture { jump(day.instant(at: $0.x / width)) }
                    // The screen still scrolls where the timeline is.
                    .simultaneousGesture(
                        DragGesture()
                            .updating($finger) { drag, finger, _ in
                                finger = drag.isAcross ? day.instant(at: drag.location.x / width) : nil
                            }
                            .onEnded { if $0.isAcross { jump(day.instant(at: $0.location.x / width)) } }
                    )
            }
            .frame(height: 56)
            .onChange(of: finger) { scrub(finger) }
            .accessibilityElement()
            .accessibilityLabel("Timeline")
            .accessibilityValue(Text(verbatim: time.map(reading.second) ?? ""))
            .accessibilityAdjustableAction { direction in
                let time = time ?? day.time.lowerBound
                jump(direction == .increment ? time + Self.step : time - Self.step)
            }
            HStack {
                Text(reading.formats.time(day.time.lowerBound))
                Spacer()
                Text(reading.formats.time(day.instant(at: 0.5)))
                Spacer()
                Text(reading.formats.time(day.time.upperBound))
            }
            .font(TypeScale.caption)
            .foregroundStyle(Palette.muted)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityHidden(true)
        }
    }

    private func draw(in context: GraphicsContext, _ size: CGSize) {
        context.fill(
            Path(CGRect(x: 0, y: size.height / 2 - 1, width: size.width, height: 2)), with: .color(Palette.outline))
        for part in recorded.parts {
            let left = day.part(at: part.lowerBound) * size.width
            // A short one can still be seen.
            let width = max(day.part(at: part.upperBound) * size.width - left, 1)
            let bar = CGRect(x: left, y: size.height / 4, width: width, height: size.height / 2)
            context.fill(Path(bar), with: .color(Palette.brand))
        }
        guard let time else { return }
        let left = min(max(day.part(at: time) * size.width - 2, 0), size.width - 4)
        let mark = CGRect(x: left, y: 0, width: 4, height: size.height)
        // The edge keeps it apart from the bars.
        context.fill(Path(mark.insetBy(dx: -2, dy: 0)), with: .color(Palette.canvas))
        context.fill(Path(roundedRect: mark, cornerRadius: 2), with: .color(Palette.ink))
    }
}

extension DragGesture.Value {
    /// The user moves along the timeline, and does not scroll.
    fileprivate var isAcross: Bool { abs(translation.width) > abs(translation.height) }
}

extension RecordingDay {
    /// How much of the day is over, from 0 to 1.
    fileprivate func part(at time: Date) -> CGFloat {
        let length = self.time.upperBound.timeIntervalSince(self.time.lowerBound)
        return CGFloat(min(max(time.timeIntervalSince(self.time.lowerBound) / length, 0), 1))
    }

    fileprivate func instant(at part: CGFloat) -> Date {
        time.lowerBound + time.upperBound.timeIntervalSince(time.lowerBound) * Double(min(max(part, 0), 1))
    }
}

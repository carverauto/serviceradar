import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// One entry of the event list.
public struct EventItem: Identifiable, Sendable {
    public let id: String
    let time: String
    let title: String
    let detail: String
    let mark: EventMark
    let sign: AlertSign?
    let trouble: Trouble?

    /// `trouble` colours the dot of an action that began something.
    public init(
        id: String, time: String, title: String, detail: String, mark: EventMark, sign: AlertSign? = nil,
        trouble: Trouble? = nil
    ) {
        self.id = id
        self.time = time
        self.title = title
        self.detail = detail
        self.mark = mark
        self.sign = sign
        self.trouble = trouble
    }

    var isOver: Bool { if case .over = mark { true } else { false } }
}

/// What happened, with the newest entry on top. A coloured bar runs from what is still open up to now.
public struct EventList: View {
    let items: [EventItem]
    let lanes: EventLanes
    let onOpen: ((String) -> Void)?
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .subheadline) private var digit = 1.0
    @ScaledMetric(relativeTo: .callout) private var middle = 20

    /// Without `onOpen` the entries cannot be pressed.
    public init(_ items: [EventItem], onOpen: ((String) -> Void)? = nil) {
        self.items = items
        self.onOpen = onOpen
        lanes = EventLanes(items.map(\.mark))
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if let onOpen {
                    Button {
                        onOpen(item.id)
                    } label: {
                        row(item, index)
                    }
                    .buttonStyle(.plain)
                } else {
                    row(item, index).accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder private func row(_ item: EventItem, _ index: Int) -> some View {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                HStack {
                    Text(item.time).font(TypeScale.label)
                    if let sign = item.sign { SignMark(sign) }
                }
                words(item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .padding(.horizontal, side)
            .contentShape(.rect)
        } else {
            HStack(alignment: .top, spacing: 0) {
                Text(item.time).font(TypeScale.detail.weight(.semibold).monospacedDigit()).lineLimit(1)
                    .padding(.top, 10).frame(width: timeWidth, alignment: .leading)
                Color.clear.frame(width: laneWidth)
                words(item, item.sign)
                    .padding(.top, 10)
                    .padding(.bottom, 11)
                    .padding(.trailing, side)
                    .overlay(alignment: .bottom) {
                        if index < items.count - 1 { tone.line.frame(height: 0.5) }
                    }
            }
            .padding(.leading, side)
            .background(alignment: .leading) { laneDrawing(index).padding(.leading, side + timeWidth) }
            .contentShape(.rect)
        }
    }

    private func words(_ item: EventItem, _ sign: AlertSign? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // What is over is quieter than what is open.
                Text(item.title).font(item.isOver ? TypeScale.body : TypeScale.heading)
                    .foregroundStyle(item.isOver ? tone.muted : tone.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let sign { SignMark(sign, size: 20) }
            }
            if !item.detail.isEmpty { Text(item.detail).font(TypeScale.detail).foregroundStyle(tone.muted) }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "02:31" needs less than "12:31 PM".
    private var timeWidth: CGFloat { digit * (items.contains { $0.time.count > 6 } ? 78 : 54) }
    private var laneWidth: CGFloat { 22 + CGFloat(lanes.count) * 9 }

    /// Each row draws its part of the lanes, so that a long entry makes them longer.
    private func laneDrawing(_ index: Int) -> some View {
        let (mark, isLast) = (items[index].mark, index == items.count - 1)
        return Canvas { context, size in
            context.bar(4, 0, 1.5, isLast ? middle : size.height, tone.outline)
            for lane in lanes.passing(index) {
                context.bar(laneX(lane), 0, 5.5, size.height, color(lane))
            }
            switch mark {
            case .open(let trouble):
                if let lane = lanes.lanes[index] {
                    // Only the lower end is round.
                    context.bar(laneX(lane), 0, 5.5, middle, color(lane))
                    context.bar(laneX(lane), middle - 5.5, 5.5, 11, color(lane), radius: 2.75)
                } else {
                    context.bar(2, middle - 5, 5.5, 10, color(trouble), radius: 2.75)
                }
            case .over(let length):
                let height = EventLanes.length(of: length)
                context.bar(-0.5, middle - height / 2 - 2.5, 10.5, height + 5, Palette.canvas, radius: 5)
                context.bar(2, middle - height / 2, 5.5, height, tone.muted, radius: 2.75)
            case .action:
                context.dot(CGPoint(x: 4.75, y: middle), 7, Palette.canvas)
                context.dot(CGPoint(x: 4.75, y: middle), 5, items[index].trouble.map(color) ?? tone.ink)
            }
        }
        .frame(width: laneWidth)
        .flipsForRightToLeftLayoutDirection(true)
        .accessibilityHidden(true)
    }

    private func laneX(_ lane: Int) -> Double { 12 + Double(lane) * 9 }

    private func color(_ lane: Int) -> Color {
        guard let index = lanes.lanes.firstIndex(of: lane), case .open(let trouble) = items[index].mark else {
            return tone.muted
        }
        return color(trouble)
    }

    private func color(_ trouble: Trouble) -> Color { trouble == .critical ? tone.critical : tone.warning }
}

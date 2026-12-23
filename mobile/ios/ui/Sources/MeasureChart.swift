import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// A measure over time. A finger on it chooses a moment, which a line marks.
public struct MeasureChart: View {
    /// What a step of VoiceOver moves, as a part of the time.
    private static let step = 1.0 / 24

    let chart: ValueChart
    let sample: Sample?
    let moment: Date?
    let sentence: String
    let value: (Double) -> String
    let time: (Date) -> String
    let axis: (Date) -> String
    let choose: (Date) -> Void
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .footnote) private var bottom = 24
    /// Of the values, which stand before the chart.
    @State private var labels: CGFloat = 0

    /// `moment` is what the user chose, and `sample` the measurement there. `sentence` is for VoiceOver,
    /// and so is `time`, which says a moment in full. `axis` is for the labels below the chart.
    public init(
        _ chart: ValueChart, sample: Sample?, moment: Date?, sentence: String, value: @escaping (Double) -> String,
        time: @escaping (Date) -> String, axis: @escaping (Date) -> String, choose: @escaping (Date) -> Void
    ) {
        self.chart = chart
        self.sample = sample
        self.moment = moment
        self.sentence = sentence
        self.value = value
        self.time = time
        self.axis = axis
        self.choose = choose
    }

    public var body: some View {
        GeometryReader { space in
            let width = space.size.width - left - side
            Canvas { context, size in draw(context, size) }
                .contentShape(.rect)
                .onTapGesture { choose(at: $0.x, width) }
                // The page still scrolls where the chart is.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8).onChanged { drag in
                        if abs(drag.translation.width) > abs(drag.translation.height) {
                            choose(at: drag.location.x, width)
                        }
                    })
        }
        .frame(height: 158 + bottom)
        .background {
            VStack { ForEach(chart.grid, id: \.place) { Text(value($0.value)).font(TypeScale.caption).fixedSize() } }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.width
                } action: {
                    labels = $0
                }
                .hidden()
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sentence)
        .accessibilityValue(spoken)
        .accessibilityAdjustableAction { direction in
            let length = chart.window.now.timeIntervalSince(chart.window.start)
            let step = (direction == .increment ? 1 : -1) * Self.step * length
            let next = (moment ?? sample?.at ?? chart.window.now) + step
            choose(min(max(next, chart.window.start), chart.window.now))
        }
    }

    /// Where the chart begins.
    private var left: CGFloat { side + labels + 8 }

    private var spoken: String {
        guard let sample, let number = sample.value else { return moment.map(time) ?? "" }
        return "\(value(number)), \(time(sample.at))"
    }

    private func choose(at x: Double, _ width: Double) {
        let part = min(1, max(0, (x - left) / max(width, 1)))
        choose(chart.window.start + part * chart.window.now.timeIntervalSince(chart.window.start))
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let (top, height, width) = (18.0, size.height - bottom - 18, size.width - left - side)
        let floor = top + height
        let color = Palette.chart[0]
        func point(_ place: Place) -> CGPoint { CGPoint(x: left + place.x * width, y: top + place.y * height) }
        for run in chart.line.runs {
            let points = run.places.map(point)
            guard let first = points.first, let last = points.last, points.count > 1 else {
                if let only = points.first { context.dot(only, 2, color) }
                continue
            }
            let area = Path {
                $0.addLines(points + [CGPoint(x: last.x, y: floor), CGPoint(x: first.x, y: floor)])
            }
            let shade = Gradient(colors: [color.opacity(0.42), color.opacity(0.16)])
            let (from, to) = (CGPoint(x: 0, y: top), CGPoint(x: 0, y: floor))
            context.fill(area, with: .linearGradient(shade, startPoint: from, endPoint: to))
            context.curve(points, color, width: 2)
        }
        for line in chart.grid {
            let y = top + line.place * height
            context.line(CGPoint(x: left, y: y), CGPoint(x: size.width - side, y: y), tone.line, width: 1)
            let label = context.resolve(Text(value(line.value)).font(TypeScale.caption).foregroundStyle(tone.muted))
            context.draw(label, at: CGPoint(x: side, y: y), anchor: .leading)
        }
        context.line(
            CGPoint(x: left, y: floor), CGPoint(x: size.width - side, y: floor), tone.outline, width: 1)
        if let at = moment ?? sample?.at {
            let x = left + chart.window.place(at) * width
            context.line(CGPoint(x: x, y: 0), CGPoint(x: x, y: floor), tone.ink, width: 1.5)
        }
        if let sample, sample.value != nil {
            let place = point(chart.place(sample))
            context.dot(place, 6.5, Palette.canvas)
            context.dot(place, 4.5, color)
        }
        drawTimes(context, size, y: floor + bottom / 2 + 2)
    }

    private func drawTimes(_ context: GraphicsContext, _ size: CGSize, y: Double) {
        func text(_ words: String) -> Text { Text(words).font(TypeScale.caption).foregroundStyle(tone.muted) }
        let (start, now) = (chart.window.start, chart.window.now)
        let (first, middle, last) = (
            text(axis(start)), text(axis(start + now.timeIntervalSince(start) / 2)), text("now")
        )
        context.draw(first, at: CGPoint(x: left, y: y), anchor: .leading)
        context.draw(last, at: CGPoint(x: size.width - side, y: y), anchor: .trailing)
        let half = context.width(middle) / 2
        let center = (left + size.width - side) / 2
        if center - half > left + context.width(first) + 12,
            center + half < size.width - side - context.width(last) - 12
        {
            context.draw(middle, at: CGPoint(x: center, y: y))
        }
    }
}

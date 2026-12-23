import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// What happened around an alert: its measures below each other on one axis of time. The names stand above their
/// lanes, so that no line crosses a word.
public struct TimeScoreView: View {
    let score: TimeScore
    let end: Date?
    let zone: TimeZone
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .subheadline) private var head = 25

    /// `end` is the end of the axis when it is not now.
    public init(
        _ score: TimeScore, end: Date? = nil, zone: TimeZone = .current, time: @escaping (Date) -> String
    ) {
        self.score = score
        self.end = end
        self.zone = zone
        self.time = time
    }

    public var body: some View {
        Drawing(score.sentence(time: time)) {
            Canvas { context, size in draw(context, size) }.frame(height: height)
        }
    }

    private var lanesHeight: Double { score.lanes.reduce(0) { $0 + head + $1.height + 7 } }
    /// What happened earlier has a line of its own, so that its words always fit.
    private var top: Double { score.earlier == nil ? head : head * 1.8 }
    private var height: Double { top + lanesHeight + head }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        func x(_ place: Double) -> Double { side + place * (size.width - side) }
        let failed = x(score.window.place(score.failedAt))
        let earlier = score.earlier.map { x(score.window.place($0.at)) }
        context.fill(
            Path(CGRect(x: failed, y: top - 4, width: size.width - failed, height: lanesHeight)),
            with: .color(Status.critical.background))
        drawTop(context, size, failed: failed)
        if let earlier { drawEarlier(context, size, at: earlier) }
        var y = top
        for lane in score.lanes {
            drawHead(context, size, lane.lane, y: y, failed: failed)
            let plot = CGRect(x: side, y: y + head, width: size.width - side, height: lane.height)
            draw(lane, in: plot, context, size, failed: failed)
            if let earlier {
                context.line(
                    CGPoint(x: earlier, y: plot.minY - 2), CGPoint(x: earlier, y: plot.maxY), tone.warning,
                    dash: [3, 3])
            }
            context.line(CGPoint(x: failed, y: plot.minY - 2), CGPoint(x: failed, y: plot.maxY), tone.ink)
            y = plot.maxY + 7
        }
        let axis = y - 5
        context.line(CGPoint(x: side, y: axis), CGPoint(x: size.width, y: axis), tone.outline, width: 1)
        var free = side
        for tick in score.window.ticks(atMost: 4, in: zone) {
            let label = Text(time(tick)).font(TypeScale.caption).foregroundStyle(tone.muted)
            let (width, place) = (context.width(label), x(score.window.place(tick)))
            guard place >= free, place + width <= size.width - side else { continue }
            context.draw(label, at: CGPoint(x: place, y: axis + 12), anchor: .leading)
            free = place + width + 12
        }
    }

    private func drawTop(_ context: GraphicsContext, _ size: CGSize, failed: Double) {
        let y = top - head * 0.64
        let title = Text(time(score.failedAt)).font(TypeScale.detail.bold()).foregroundStyle(tone.ink)
        let now = Text(end.map(time) ?? "now").font(TypeScale.caption).foregroundStyle(tone.muted)
        let half = context.width(title) / 2
        let end = size.width - side - context.width(now) - 8
        let middle = min(max(failed, side + half), end - half)
        context.draw(title, at: CGPoint(x: middle, y: y))
        context.draw(now, at: CGPoint(x: size.width - side, y: y), anchor: .trailing)
    }

    private func drawEarlier(_ context: GraphicsContext, _ size: CGSize, at place: Double) {
        guard let earlier = score.earlier else { return }
        let y = head * 0.36
        let label = context.fitted("\(time(earlier.at)) \(earlier.what)", in: size.width - 2 * side) {
            Text($0).font(TypeScale.label.weight(.semibold)).foregroundStyle(Status.warning.foreground)
        }
        let start = max(side, min(place, size.width - side - context.width(label)))
        context.draw(label, at: CGPoint(x: start, y: y), anchor: .leading)
        context.line(
            CGPoint(x: place, y: y + head * 0.4), CGPoint(x: place, y: top), tone.warning, dash: [3, 3])
    }

    private func drawHead(
        _ context: GraphicsContext, _ size: CGSize, _ lane: ScoreLane, y: Double, failed: Double
    ) {
        let middle = y + head / 2
        let name = Text(lane.name).font(TypeScale.label.weight(.semibold)).foregroundStyle(tone.ink)
        // It stands in the red part or before it, but not on its edge.
        let room = size.width - side - failed - 6
        let values = [TypeScale.detail, TypeScale.caption].map { font in
            Text(lane.value).font(font.bold().monospacedDigit())
                .foregroundStyle(lane.isFault ? tone.criticalText : tone.ink)
        }
        let fitting = values.first { context.width($0) <= room }
        let roomBefore = failed - 6 - 12 - context.width(name) - side
        let before = fitting == nil ? values.first { context.width($0) <= roomBefore } : nil
        let value = fitting ?? before ?? values[1]
        let right = before == nil ? size.width - side : failed - 6
        let free = right - context.width(value) - 12
        context.draw(
            context.fitted(lane.name, in: free - side) {
                Text($0).font(TypeScale.label.weight(.semibold)).foregroundStyle(tone.ink)
            }, at: CGPoint(x: side, y: middle), anchor: .leading)
        context.draw(value, at: CGPoint(x: right, y: middle), anchor: .trailing)
        guard let before = lane.before else { return }
        let words = Text("\(before) before").font(TypeScale.caption).foregroundStyle(tone.muted)
        let end = min(failed - 8, free)
        if end - context.width(words) > side + context.width(name) + 8 {
            context.draw(words, at: CGPoint(x: end, y: middle), anchor: .trailing)
        }
    }

    private func draw(
        _ lane: TimeScore.Lane, in plot: CGRect, _ context: GraphicsContext, _ size: CGSize, failed: Double
    ) {
        func point(_ place: Place) -> CGPoint {
            CGPoint(x: plot.minX + place.x * plot.width, y: plot.minY + 2 + place.y * (plot.height - 4))
        }
        func area(_ points: [CGPoint], _ color: Color, _ opacity: Double) {
            guard let first = points.first, let last = points.last else { return }
            let ends = [CGPoint(x: last.x, y: plot.maxY), CGPoint(x: first.x, y: plot.maxY)]
            context.fill(Path { $0.addLines(points + ends) }, with: .color(color.opacity(opacity)))
        }
        switch lane.shape {
        case .line(let runs, let end):
            for run in runs { context.curve(run.places.map(point), tone.ink, width: 1.8) }
            guard let end else { return }
            let last = point(end)
            for (dx, dy) in [(4.2, 4.2), (4.2, -4.2)] {
                context.line(
                    CGPoint(x: last.x - dx, y: last.y - dy), CGPoint(x: last.x + dx, y: last.y + dy), tone.critical,
                    width: 2.4)
            }
        case .steps(let places):
            let points = places.map(point)
            context.line(points[0], points[1], tone.outline, width: 2)
            area(Array(points.dropFirst()), tone.critical, 0.3)
            context.stroke(
                Path { $0.addLines(Array(points.dropFirst())) }, with: .color(tone.critical), lineWidth: 2)
        case .area(let runs):
            for run in runs {
                area(run.places.map(point), Palette.chart[0], 0.22)
                context.curve(run.places.map(point), Palette.chart[0], width: 2)
            }
        case .bars(let bars):
            for bar in bars {
                let (start, end) = (x(bar.start, plot), x(bar.end, plot))
                let height = max(1.5, bar.height * plot.height)
                context.bar(
                    start + 0.8, plot.maxY - height, max(1, end - start - 1.8), height,
                    bar.isAfterFailure ? tone.critical : tone.muted, radius: 1)
            }
        }
    }

    private func x(_ place: Double, _ plot: CGRect) -> Double { plot.minX + place * plot.width }
}

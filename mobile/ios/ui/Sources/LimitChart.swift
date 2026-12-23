import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The measurement that raised an alert, with its limit.
public struct LimitChart: View {
    let drawing: LimitDrawing
    let end: Date?
    let isNow: Bool
    let value: (Double) -> String
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .footnote) private var bottom = 26

    /// `end` is the end of the axis when it is not now. `isNow` when the last value is the one of now.
    public init(
        _ drawing: LimitDrawing, end: Date? = nil, isNow: Bool = true, value: @escaping (Double) -> String,
        time: @escaping (Date) -> String
    ) {
        self.drawing = drawing
        self.end = end
        self.isNow = isNow
        self.value = value
        self.time = time
    }

    public var body: some View {
        Drawing(drawing.sentence(isNow: isNow, value: value, time: time)) {
            Canvas { context, size in draw(context, size) }.frame(height: 164 + bottom)
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let labels = drawing.grid.map { line in
            Text(value(line.value)).font(TypeScale.caption).foregroundStyle(tone.muted)
        }
        let right = size.width - side - (labels.map(context.width).max() ?? 0) - 10
        let (top, height) = (12.0, size.height - bottom - 12)
        func point(_ place: Place) -> CGPoint {
            CGPoint(x: side + place.x * (right - side), y: top + place.y * height)
        }
        for (line, label) in zip(drawing.grid, labels) {
            let y = top + line.place * height
            context.line(CGPoint(x: side, y: y), CGPoint(x: right, y: y), tone.line, width: 1)
            context.draw(label, at: CGPoint(x: size.width - side, y: y), anchor: .trailing)
        }
        if let limit = drawing.limitPlace { fill(context, to: top + limit * height, point) }
        for run in drawing.line.runs {
            let points = run.places.map(point)
            if points.count == 1 {
                context.dot(points[0], 1.5, run.isBeyond ? tone.warning : tone.muted)
            } else {
                context.curve(points, run.isBeyond ? tone.warning : tone.muted, width: run.isBeyond ? 2.5 : 1.8)
            }
        }
        if let last = drawing.line.last {
            let isBeyond = drawing.line.runs.last?.isBeyond ?? false
            context.dot(point(last), 4, isBeyond ? tone.warning : tone.ink)
        }
        drawTimes(context, size, right: right, bottom: top + height) { side + $0 * (right - side) }
        if let limit = drawing.limitPlace, let words = drawing.limitText(value) {
            let y = top + limit * height
            context.line(CGPoint(x: side, y: y), CGPoint(x: right, y: y), tone.ink, dash: [4, 3])
            let label = context.resolve(Text(words).font(TypeScale.caption.bold()).foregroundStyle(tone.ink))
            let size = label.measure(in: CGSize(width: Double.infinity, height: .infinity))
            // The part beyond the limit is as full as a line.
            let curves = drawing.line.runs.map { run in
                Path { path in
                    path.addLines(run.places.map(point))
                    if run.isBeyond, let first = run.places.first, let last = run.places.last {
                        path.addLines([CGPoint(x: point(last).x, y: y), CGPoint(x: point(first).x, y: y)])
                        path.closeSubpath()
                    }
                }
            }
            context.draw(label, in: place(size, y, side...right, curves))
        }
    }

    /// At the left or right end of the limit, above or below it: the first place that no curve crosses.
    private func place(_ size: CGSize, _ y: Double, _ room: ClosedRange<Double>, _ curves: [Path]) -> CGRect {
        let (above, below) = (y - size.height - 3, y + 3)
        let places = [
            (room.lowerBound, above), (room.lowerBound, below), (room.upperBound - size.width, above),
            (room.upperBound - size.width, below),
        ].map { CGRect(origin: CGPoint(x: $0, y: $1), size: size) }
        let strokes = curves.map { $0.strokedPath(StrokeStyle(lineWidth: 3)) }
        let free = places.first { (place: CGRect) -> Bool in
            place.minY >= 0
                && strokes.allSatisfy { (stroke: Path) -> Bool in !stroke.cgPath.intersects(Path(place).cgPath) }
                && curves.allSatisfy { (curve: Path) -> Bool in !curve.contains(CGPoint(x: place.midX, y: place.midY)) }
        }
        return free ?? places[above < 0 ? 1 : 0]
    }

    /// The part beyond the limit.
    private func fill(_ context: GraphicsContext, to y: Double, _ point: (Place) -> CGPoint) {
        for run in drawing.line.runs where run.isBeyond {
            guard let first = run.places.first, let last = run.places.last else { continue }
            let ends = [CGPoint(x: point(last).x, y: y), CGPoint(x: point(first).x, y: y)]
            context.fill(Path { $0.addLines(run.places.map(point) + ends) }, with: .color(tone.warning.opacity(0.25)))
        }
    }

    private func drawTimes(
        _ context: GraphicsContext, _ size: CGSize, right: Double, bottom: Double, _ x: (Double) -> Double
    ) {
        let y = bottom + 16
        let start = Text(time(drawing.window.start)).font(TypeScale.caption).foregroundStyle(tone.muted)
        let now = Text(end.map(time) ?? "now").font(TypeScale.caption).foregroundStyle(tone.muted)
        let end = right - context.width(now) - 8
        context.draw(now, at: CGPoint(x: right, y: y), anchor: .trailing)
        let startEnd = side + context.width(start) + 20
        func drawStart() { context.draw(start, at: CGPoint(x: side, y: y), anchor: .leading) }
        guard let since = drawing.beyondSince, !drawing.isBeyondFromStart else { return drawStart() }
        let place = x(drawing.window.place(since))
        let label = Text(time(since)).font(TypeScale.caption.bold()).foregroundStyle(tone.ink)
        let width = context.width(label)
        // It matters more than the start of the axis, which gives way to it.
        let free = max(side, min(place - width / 2, end - width))
        if free >= startEnd { drawStart() }
        guard free + width <= end + 1, let limit = drawing.limitPlace else { return }
        context.line(
            CGPoint(x: place, y: 12 + limit * (bottom - 12)), CGPoint(x: place, y: bottom + 4), tone.outline, width: 1.5
        )
        context.draw(label, at: CGPoint(x: free, y: y), anchor: .leading)
    }
}

import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The replies of a device until it stopped, and the time since then.
public struct RepliesChart: View {
    let replies: LastReplies
    let end: String
    let value: (Double) -> String
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .footnote) private var bottom = 24

    /// `end` is the word at the end of the axis.
    public init(
        _ replies: LastReplies, end: String = "now", value: @escaping (Double) -> String,
        time: @escaping (Date) -> String
    ) {
        self.replies = replies
        self.end = end
        self.value = value
        self.time = time
    }

    public var body: some View {
        Drawing(replies.sentence(value: value, time: time)) {
            Canvas { context, size in draw(context, size) }.frame(height: 100 + bottom)
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let chart = replies.chart
        let (top, height, width) = (8.0, size.height - bottom - 8, size.width - side)
        let floor = top + height
        func point(_ place: Place) -> CGPoint { CGPoint(x: side + place.x * width, y: top + place.y * height) }
        let stop = side + chart.window.place(replies.last.at) * width
        // It still does not answer, so this runs off the screen.
        context.bar(stop, 0, size.width - stop, floor, tone.critical.opacity(0.1))
        var labels: [(text: GraphicsContext.ResolvedText, at: CGPoint, anchor: UnitPoint)] = []
        for line in chart.grid {
            let y = top + line.place * height
            context.line(CGPoint(x: side, y: y), CGPoint(x: stop, y: y), tone.line, width: 1)
            let label = context.resolve(Text(value(line.value)).font(TypeScale.caption).foregroundStyle(tone.muted))
            // The words of a line at the top stand below it.
            let isHigh = y - 1 < label.measure(in: size).height
            labels.append((label, CGPoint(x: side, y: isHigh ? y + 2 : y - 1), isHigh ? .topLeading : .bottomLeading))
        }
        context.line(CGPoint(x: side, y: floor), CGPoint(x: size.width, y: floor), tone.outline, width: 1)
        for run in chart.line.runs {
            let points = run.places.map(point)
            if points.count == 1 {
                context.dot(points[0], 1.5, tone.ink)
            } else {
                context.curve(points, tone.ink, width: 2)
            }
        }
        for label in labels {
            // The words stay clear where the line crosses them.
            let (box, y) = (label.text.measure(in: size), label.at.y)
            let from = label.anchor == .topLeading ? y : y - box.height
            context.bar(side, from, box.width + 4, box.height, Palette.canvas.opacity(0.8), radius: 4)
            context.draw(label.text, at: label.at, anchor: label.anchor)
        }
        context.line(CGPoint(x: stop, y: 0), CGPoint(x: stop, y: floor), tone.ink, width: 1.5)
        let last = point(chart.place(replies.last))
        context.cross(CGPoint(x: stop, y: last.y), 5, tone.critical, width: 2.4)
        let words = Text("No reply").font(TypeScale.label).foregroundStyle(tone.criticalText)
        if context.width(words) + 16 < size.width - stop {
            context.draw(words, at: CGPoint(x: (stop + size.width) / 2, y: floor / 2), anchor: .center)
        }
        drawTimes(context, size, stop: stop, y: floor + bottom / 2 + 2)
    }

    private func drawTimes(_ context: GraphicsContext, _ size: CGSize, stop: Double, y: Double) {
        let since = Text(time(replies.last.at)).font(TypeScale.caption.bold()).foregroundStyle(tone.ink)
        let half = context.width(since) / 2
        let center = min(max(stop, side + half), size.width - side - half)
        context.draw(since, at: CGPoint(x: center, y: y))
        let start = Text(time(replies.chart.window.start)).font(TypeScale.caption).foregroundStyle(tone.muted)
        if side + context.width(start) + 10 < center - half {
            context.draw(start, at: CGPoint(x: side, y: y), anchor: .leading)
        }
        let last = Text(end).font(TypeScale.caption).foregroundStyle(tone.muted)
        if size.width - side - context.width(last) - 10 > center + half {
            context.draw(last, at: CGPoint(x: size.width - side, y: y), anchor: .trailing)
        }
    }
}

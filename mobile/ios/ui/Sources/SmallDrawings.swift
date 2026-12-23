import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The newest values of one measure beside its name in a row. It has no axis, so the row says the value in words.
public struct SmallLine: View {
    let samples: [Sample]
    let limit: Limit?
    @Environment(\.tone) private var tone

    public init(_ samples: [Sample], limit: Limit? = nil) {
        self.samples = samples
        self.limit = limit
    }

    public var body: some View {
        Canvas { context, size in
            let line = MeasuredLine(small: samples, limit: limit)
            func point(_ place: Place) -> CGPoint {
                CGPoint(x: place.x * (size.width - 4), y: 3 + place.y * (size.height - 6))
            }
            if let limit {
                let y = 3 + MeasuredLine.limitPlace(small: samples, limit: limit) * (size.height - 6)
                context.line(CGPoint(x: 0, y: y), CGPoint(x: size.width, y: y), tone.muted, width: 1, dash: [2, 3])
            }
            for run in line.runs {
                context.curve(
                    run.places.map(point), run.isBeyond ? tone.warning : tone.muted, width: run.isBeyond ? 3 : 1.6)
            }
            if let last = line.last { context.dot(point(last), 2.6, tone.ink) }
        }
        .frame(width: 84, height: 26)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}

/// Whether something answered: a thin line while it did, a block while it did not, hatched when nobody knows.
public struct AnswerStrip: View {
    public struct Gap: Equatable, Sendable {
        let from: Date
        let to: Date?
        let isUnknown: Bool

        /// `to` is nil while it lasts.
        public init(from: Date, to: Date?, isUnknown: Bool = false) {
            self.from = from
            self.to = to
            self.isUnknown = isUnknown
        }
    }

    let gaps: [Gap]
    let window: TimeWindow
    let height: CGFloat
    @Environment(\.tone) private var tone

    public init(_ gaps: [Gap], in window: TimeWindow, height: CGFloat = 16) {
        self.gaps = gaps
        self.window = window
        self.height = height
    }

    public var body: some View {
        Canvas { context, size in
            var end = 0.0
            for gap in gaps.sorted(by: { $0.from < $1.from }) {
                let start = max(end, min(size.width - 3, window.place(gap.from) * size.width))
                let stop = max(start + 3, window.place(gap.to ?? window.now) * size.width)
                context.bar(end, 3, start - end - 1, 2, tone.outline)
                let block = CGRect(x: start, y: 3, width: stop - start, height: size.height - 3)
                if gap.isUnknown {
                    draw(hatch: block, in: context)
                } else {
                    context.bar(block.minX, 3, block.width, block.height, tone.critical, radius: 1.5)
                }
                end = stop + 1
            }
            context.bar(end, 3, size.width - end, 2, tone.outline)
        }
        .frame(height: height)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private func draw(hatch block: CGRect, in context: GraphicsContext) {
        var context = context
        context.clip(to: Path(block))
        for x in stride(from: block.minX - block.height, to: block.maxX, by: 5) {
            context.line(CGPoint(x: x, y: block.maxY), CGPoint(x: x + block.height, y: block.minY), tone.outline)
        }
    }
}

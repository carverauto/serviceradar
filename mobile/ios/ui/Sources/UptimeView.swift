import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// When a device answered: a line while it did, a red tick for each outage with its length beside it, hatched where
/// nobody knows.
public struct UptimeView: View {
    let strip: UptimeStrip
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .footnote) private var word = 18

    public init(_ strip: UptimeStrip, time: @escaping (Date) -> String) {
        self.strip = strip
        self.time = time
    }

    public var body: some View {
        Drawing(strip.sentence(time: time)) {
            Canvas { context, size in draw(context, size) }
                .frame(height: 6 + 2 * word + 6)
                .padding(.horizontal, side)
        }
    }

    private struct Block {
        let span: UptimeStrip.Span
        let rect: CGRect
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let blocks = strip.spans.map { span in
            let (from, to) = (strip.window.place(span.from) * size.width, strip.window.place(span.to) * size.width)
            // A short outage can still be seen, also the one that goes on now.
            let width = span.state == .online ? to - from : max(3, to - from)
            let x = min(from, size.width - width)
            return Block(span: span, rect: CGRect(x: x, y: 2, width: width, height: span.state == .online ? 3 : word))
        }
        for block in blocks where block.span.state == .online {
            context.bar(block.rect.minX, 2, block.rect.width, 3, tone.outline)
        }
        for block in blocks where block.span.state == .unknown { context.hatch(block.rect, tone.outline) }
        for block in blocks where block.span.state == .offline {
            context.bar(block.rect.minX - 1, 0, block.rect.width + 2, word + 2, Palette.canvas)
            context.bar(block.rect.minX, 2, block.rect.width, word, tone.critical, radius: 1)
        }
        drawLengths(context, size, blocks)
        drawTimes(context, size, blocks)
    }

    /// At the right of what they are about, or at its left. The longest outages come first.
    private func drawLengths(_ context: GraphicsContext, _ size: CGSize, _ blocks: [Block]) {
        var taken = blocks.filter { $0.span.state != .online }.map(\.rect)
        func draw(_ words: String, _ rect: CGRect) {
            let text = Text(words).font(TypeScale.caption.weight(.semibold)).foregroundStyle(tone.ink)
            let width = context.width(text)
            let places = [rect.maxX + 6, rect.minX - 6 - width].map {
                CGRect(x: $0, y: 6, width: width, height: word - 3)
            }
            let free = places.first { place in
                place.minX >= 0 && place.maxX <= size.width
                    && taken.allSatisfy { !$0.intersects(place.insetBy(dx: -3, dy: 0)) }
            }
            guard let free else { return }
            context.draw(text, at: CGPoint(x: free.minX, y: free.midY + 1), anchor: .leading)
            taken.append(free)
        }
        for span in strip.named {
            if let block = blocks.first(where: { $0.span == span }) { draw(durationText(span.length), block.rect) }
        }
        for block in blocks where block.span.state == .unknown { draw("no data", block.rect) }
    }

    /// The two ends, and the days of the longest outages where there is room.
    private func drawTimes(_ context: GraphicsContext, _ size: CGSize, _ blocks: [Block]) {
        let y = 6 + word * 1.5
        var taken: [ClosedRange<Double>] = []
        func draw(_ words: String, at x: Double, _ anchor: Double) {
            let text = Text(words).font(TypeScale.caption).foregroundStyle(tone.muted)
            let width = context.width(text)
            let start = min(max(x - anchor * width, 0), max(size.width - width, 0))
            guard taken.allSatisfy({ start > $0.upperBound + 12 || start + width < $0.lowerBound - 12 }) else { return }
            context.draw(text, at: CGPoint(x: start, y: y), anchor: .leading)
            taken.append(start...(start + width))
        }
        draw("now", at: size.width, 1)
        draw(time(strip.window.start), at: 0, 0)
        for span in strip.named {
            if let block = blocks.first(where: { $0.span == span }) { draw(time(span.from), at: block.rect.midX, 0.5) }
        }
    }
}

import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The outages of the last 24 hours. It takes the whole width of the page.
public struct DayLanesView: View {
    let lanes: DayLanes
    let zone: TimeZone
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .subheadline) private var step = 31

    public init(_ lanes: DayLanes, zone: TimeZone = .current, time: @escaping (Date) -> String) {
        self.lanes = lanes
        self.zone = zone
        self.time = time
    }

    public var body: some View {
        Drawing(lanes.sentence) {
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                Canvas { context, size in draw(context, size) }.frame(height: step * Double(lineCount) + 26)
                Text("Outages in 24 hours. Deeper means more devices.")
                    .font(TypeScale.caption).foregroundStyle(tone.muted).padding(.horizontal, side)
            }
        }
    }

    private var lineCount: Int { lanes.rows.count + (lanes.otherSites > 0 ? 1 : 0) }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let names = lanes.rows.map { row in
            context.fitted(row.name, in: size.width * 0.36) {
                Text($0).font(TypeScale.detail.weight(.medium)).foregroundStyle(tone.ink)
            }
        }
        let widest = names.map(context.width).max() ?? 0
        let left = widest > 0 ? side + widest + 16 : side
        func x(_ place: Double) -> Double { left + place * (size.width - left) }
        let half = step * 0.35

        for (index, row) in lanes.rows.enumerated() {
            let y = half + step * Double(index)
            context.draw(names[index], at: CGPoint(x: side, y: y + 1), anchor: .leading)
            context.bar(left, y, size.width - left + 8, 2, tone.outline)
            for block in row.blocks {
                context.bar(
                    x(block.start), y, max(4, x(block.end) - x(block.start)), block.depth, tone.critical, radius: 1.5)
            }
            if let named = row.named {
                let label = Text(row.label).font(TypeScale.caption).foregroundStyle(tone.muted)
                let end = max(x(named.end), x(named.start) + 4) + 7
                let isRight = end + context.width(label) < size.width - side
                let place = CGPoint(x: isRight ? end : x(named.start) - 7, y: y + 4)
                context.draw(label, at: place, anchor: isRight ? .topLeading : .topTrailing)
            }
        }
        if lanes.otherSites > 0 {
            let y = half + step * Double(lanes.rows.count)
            let label = Text(lanes.otherSitesText).font(TypeScale.detail).foregroundStyle(tone.muted)
            context.draw(label, at: CGPoint(x: side, y: y + 1), anchor: .leading)
            let start = max(left, side + context.width(label) + 10)
            context.bar(start, y, size.width - start + 8, 2, tone.outline)
        }
        drawTimes(context, size, x)
    }

    private func drawTimes(_ context: GraphicsContext, _ size: CGSize, _ x: (Double) -> Double) {
        let y = step * Double(lineCount)
        let now = Text("now").font(TypeScale.caption.bold()).foregroundStyle(tone.ink)
        context.draw(now, at: CGPoint(x: size.width - side, y: y + 17), anchor: .trailing)
        let end = size.width - side - context.width(now) - 10
        var free = side
        for tick in lanes.window.ticks(atMost: 5, in: zone) {
            let place = x(lanes.window.place(tick))
            let label = Text(time(tick)).font(TypeScale.caption).foregroundStyle(tone.muted)
            let half = context.width(label) / 2
            guard place - half >= free, place + half <= end else { continue }
            context.line(CGPoint(x: place, y: y + 2), CGPoint(x: place, y: y + 8), tone.outline)
            context.draw(label, at: CGPoint(x: place, y: y + 17))
            free = place + half + 8
        }
    }
}

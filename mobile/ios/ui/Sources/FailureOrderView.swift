import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// Who stopped answering first. The page gives it its whole width: what is still open runs off the edge.
public struct FailureOrderView: View {
    let order: FailureOrder
    let end: Date?
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .subheadline) private var top = 26

    /// `end` is the time of an old state, and nil for the state of now.
    public init(_ order: FailureOrder, end: Date? = nil, time: @escaping (Date) -> String) {
        self.order = order
        self.end = end
        self.time = time
    }

    public var body: some View {
        Drawing(order.sentence(time: time)) {
            Canvas { context, size in draw(context, size) }.frame(height: top + order.height + 4)
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let counts = order.rows.map { row in row.count.map { count("\($0)") } }
        let countWidth = counts.compactMap { $0.map(context.width) }.max().map { $0 + 10 } ?? 0
        let most = size.width * 0.45 - countWidth
        let names = order.rows.map { row in context.fitted(row.name, in: most) { name($0, row.isFirst) } }
        let left = side + (names.map(context.width).max() ?? 0) + countWidth + 12
        func x(_ place: Double) -> Double { left + place * (size.width - left) }
        let first = x(order.firstPlace)

        context.line(
            CGPoint(x: first, y: top - 7), CGPoint(x: first, y: top + order.height + 4), tone.ink)
        let title = Text(time(order.first)).font(TypeScale.detail.bold()).foregroundStyle(tone.ink)
        let half = context.width(title) / 2
        let now = Text(end.map(time) ?? "now").font(TypeScale.caption).foregroundStyle(tone.muted)
        let end = size.width - side - context.width(now) - 8
        context.draw(title, at: CGPoint(x: min(max(first, side + half), end - half), y: (top - 7) / 2))
        context.draw(now, at: CGPoint(x: size.width - side, y: (top - 7) / 2), anchor: .trailing)

        for (index, row) in order.rows.enumerated() {
            let middle = top + row.top + row.height / 2
            context.draw(names[index], at: CGPoint(x: side, y: middle), anchor: .leading)
            if let count = counts[index] {
                context.draw(count, at: CGPoint(x: left - 12, y: middle), anchor: .trailing)
            }
            // A band has one line for all of it, at the first of its steps.
            for bar in order.isBands ? Array(row.bars.prefix(1)) : row.bars {
                let y = top + bar.top + bar.height / 2
                context.line(CGPoint(x: left, y: y), CGPoint(x: x(bar.start) - 2, y: y), tone.outline)
            }
            for bar in row.bars {
                let start = x(bar.start)
                context.bar(
                    start, top + bar.top, size.width - start + 8, bar.height, tone.critical, radius: Radius.bar)
            }
        }
    }

    private func name(_ name: String, _ isFirst: Bool) -> Text {
        Text(name).font(TypeScale.detail.weight(isFirst ? .bold : .medium)).foregroundStyle(tone.ink)
    }

    private func count(_ count: String) -> Text {
        Text(count).font(TypeScale.detail.bold().monospacedDigit()).foregroundStyle(tone.ink)
    }
}

/// The same for several sites. The pale part of a block is what still answers there.
public struct SiteOrderView: View {
    let sites: [FailedSite]
    let now: Date
    let end: Date?
    let time: (Date) -> String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .subheadline) private var line = 38
    @ScaledMetric(relativeTo: .subheadline) private var top = 26

    /// `end` is the time of an old state, and nil for the state of now.
    public init(_ sites: [FailedSite], now: Date, end: Date? = nil, time: @escaping (Date) -> String) {
        self.sites = sites
        self.end = end
        self.now = now
        self.time = time
    }

    public var body: some View {
        if let order = SiteOrder(sites, now: now, line: line) {
            Drawing(order.sentence(time: time)) {
                Canvas { context, size in draw(order, context, size) }.frame(height: top + order.height)
            }
        }
    }

    private func draw(_ order: SiteOrder, _ context: GraphicsContext, _ size: CGSize) {
        let names = order.rows.map { row in
            context.fitted(row.site.name, in: size.width * 0.36) {
                Text($0).font(TypeScale.detail.bold()).foregroundStyle(tone.ink)
            }
        }
        let numbers = order.rows.map { row in
            Text("\(row.site.offline) of \(row.site.devices)").font(TypeScale.detail).foregroundStyle(tone.ink)
        }
        let left = side + ((names + numbers).map(context.width).max() ?? 0) + 20
        let nowText = Text(end.map(time) ?? "now").font(TypeScale.caption).foregroundStyle(tone.muted)
        context.draw(nowText, at: CGPoint(x: size.width - side, y: 10), anchor: .trailing)
        for (index, row) in order.rows.enumerated() {
            let start = left + row.start * (size.width - left)
            let middle = top + row.top + row.height / 2
            context.draw(names[index], at: CGPoint(x: side, y: middle), anchor: .bottomLeading)
            context.draw(numbers[index], at: CGPoint(x: side, y: middle), anchor: .topLeading)
            context.line(CGPoint(x: left, y: middle), CGPoint(x: start - 2, y: middle), tone.outline)
            let label = Text(time(row.site.at)).font(TypeScale.detail.bold()).foregroundStyle(tone.ink)
            context.draw(label, at: CGPoint(x: start - 7, y: middle - 2), anchor: .bottomTrailing)
            let (blockTop, width) = (top + row.blockTop, size.width - start + 8)
            context.bar(start, blockTop, width, row.blockHeight, tone.critical.opacity(0.22), radius: Radius.bar)
            context.bar(
                start, blockTop + row.blockHeight - row.offlineHeight, width, row.offlineHeight, tone.critical,
                radius: Radius.bar)
        }
    }
}

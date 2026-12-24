import Charts
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// Lines over time with their axes, and a legend when there is more than one.
struct LineChartView: View {
    let chart: LineChart
    /// Larger text needs more room between the lines of the grid.
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 160
    /// The first and the last number of the axis reach this far out of the chart.
    @ScaledMetric(relativeTo: .caption) private var halfLine: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            if let unit = chart.unit { Text(unit) }
            ChartLines(chart: chart)
                .chartYAxis {
                    AxisMarks(position: .leading, values: chart.ticks.map(\.y)) { value in
                        AxisGridLine().foregroundStyle(Palette.line)
                        AxisValueLabel {
                            if chart.ticks.indices.contains(value.index) {
                                Text(chart.ticks[value.index].text)
                                    .font(TypeScale.caption)
                                    .foregroundStyle(Palette.muted)
                            }
                        }
                    }
                }
                .frame(height: min(height, 320))
                .padding(.vertical, halfLine)
            HStack {
                Text(chart.start)
                Spacer()
                if chart.end != chart.start { Text(chart.end) }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            if chart.lines.count > 1 { legend }
        }
        .font(TypeScale.caption)
        .foregroundStyle(Palette.muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: chart.description))
    }

    private var legend: some View {
        FlowLayout(spacing: Spacing.medium, lineSpacing: Spacing.xsmall) {
            ForEach(Array(chart.lines.enumerated()), id: \.offset) { _, line in
                HStack(spacing: Spacing.xsmall) {
                    Capsule().fill(line.shownColor).frame(width: Spacing.medium, height: 3)
                    Text(line.name).foregroundStyle(Palette.ink)
                    Text(line.latest)
                }
            }
        }
    }
}

/// A small chart without axes, next to a value.
struct TrendView: View {
    let chart: LineChart

    var body: some View {
        ChartLines(chart: chart)
            .chartYAxis(.hidden)
            .frame(height: 40)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: chart.description))
    }
}

private struct ChartLines: View {
    /// A line between two gaps, or a single point.
    private struct Part: Identifiable {
        let id: String
        let color: Color
        let spots: [LineChart.Spot]
    }

    let chart: LineChart

    /// The first line is the most important one, so it is drawn last.
    private var parts: [Part] {
        chart.lines.enumerated().reversed().flatMap { index, line in
            line.parts.enumerated().map { Part(id: "\(index)/\($0.offset)", color: line.shownColor, spots: $0.element) }
        }
    }

    var body: some View {
        Chart {
            ForEach(parts) { part in
                if part.spots.count == 1 {
                    point(part)
                } else {
                    if chart.isArea { area(part) }
                    line(part)
                }
            }
        }
        .chartXScale(domain: 0.0...1.0)
        .chartYScale(domain: 0.0...1.0)
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
    }

    private func point(_ part: Part) -> some ChartContent {
        ForEach(Array(part.spots.enumerated()), id: \.offset) { _, spot in
            PointMark(x: .value("Time", spot.x), y: .value("Value", spot.y))
                .foregroundStyle(part.color)
        }
    }

    private func line(_ part: Part) -> some ChartContent {
        ForEach(Array(part.spots.enumerated()), id: \.offset) { _, spot in
            LineMark(
                x: .value("Time", spot.x), y: .value("Value", spot.y), series: .value("Part", part.id)
            )
            .foregroundStyle(part.color)
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    private func area(_ part: Part) -> some ChartContent {
        ForEach(Array(part.spots.enumerated()), id: \.offset) { _, spot in
            AreaMark(
                x: .value("Time", spot.x), yStart: .value("Zero", chart.zero), yEnd: .value("Value", spot.y),
                series: .value("Part", part.id)
            )
            .foregroundStyle(part.color.opacity(0.12))
        }
    }
}

extension LineChart.Line {
    fileprivate var shownColor: Color {
        guard let color, Palette.chart.indices.contains(color) else { return Palette.muted }
        return Palette.chart[color]
    }
}

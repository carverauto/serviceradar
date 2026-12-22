import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

struct PanelCard: View {
    let title: String
    let basemap: Basemap?
    let view: PanelView
    let retry: () -> Void
    let openInBrowser: () -> Void
    let openLink: (MapLink, _ title: String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(TypeScale.heading).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if view.isLoading { ProgressView().controlSize(.small).accessibilityLabel("Loading") }
            }
            content
            ForEach(view.notes, id: \.self) { note in
                Text(note).font(TypeScale.caption).foregroundStyle(Palette.muted)
            }
            if view.canRetry { Button("Try again") { retry() }.foregroundStyle(Palette.brand) }
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.surface))
        .overlay { RoundedRectangle(cornerRadius: Radius.surface).strokeBorder(Palette.line) }
    }

    @ViewBuilder private var content: some View {
        switch view.body {
        case .empty: EmptyView()
        case .message(let text): Text(text).font(TypeScale.body).foregroundStyle(Palette.muted)
        case .unsupported(let text):
            Text(text).font(TypeScale.body).foregroundStyle(Palette.muted)
            Button("Open in browser") { openInBrowser() }.foregroundStyle(Palette.brand)
        case .figure(let figure): FigureView(figure: figure)
        case .chart(let chart): LineChartView(chart: chart)
        case .rows(let rows, let description): RowsView(rows: rows, description: description)
        case .map(let map): MapPanel(title: title, map: map, basemap: basemap, openLink: openLink)
        }
    }
}

private struct FigureView: View {
    let figure: PanelView.Figure

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            Text(figure.text).font(TypeScale.metric)
            if let label = figure.label { Text(breakable(label)).font(TypeScale.body).foregroundStyle(Palette.muted) }
            if let status = figure.status { StatusMark(severity: status) }
            if let meter = figure.meter {
                BarTrack(start: 0, end: meter.filled, color: figure.status?.color ?? Palette.brand)
                    .padding(.vertical, Spacing.xsmall)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: meter.description))
            }
            if let detail = figure.detail { Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted) }
            if let trend = figure.trend { TrendView(chart: trend) }
        }
    }

    /// Lets a name such as host01.example.com break after a dot. Without a place to break, it gets a hyphen.
    private func breakable(_ text: String) -> String { text.replacing(".", with: ".\u{200B}") }
}

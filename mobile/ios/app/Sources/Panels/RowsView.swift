import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// The rows of a list, a table or a bar chart.
struct RowsView: View {
    private struct Details: Identifiable {
        let id: Int
        let row: RowView
    }

    let rows: [RowView]
    /// What a screen reader says before the rows.
    let description: String?
    @State private var showsAll = false
    @State private var details: Details?

    var body: some View {
        let shown = showsAll ? rows : Array(rows.prefix(RowView.first))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, row in
                if index > 0 { Rectangle().fill(Palette.line).frame(height: 1).accessibilityHidden(true) }
                item(index, row)
            }
            if shown.count < rows.count {
                Button {
                    showsAll = true
                } label: {
                    Text(verbatim: "Show all (\(rows.count))")
                }
                .padding(.top, Spacing.small)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: description ?? ""))
        .sheet(item: $details) { DetailsView(row: $0.row) }
    }

    @ViewBuilder private func item(_ index: Int, _ row: RowView) -> some View {
        if row.fields.isEmpty {
            RowItem(row: row).accessibilityElement(children: .combine)
        } else {
            Button {
                details = Details(id: index, row: row)
            } label: {
                RowItem(row: row)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Show details")
        }
    }
}

private struct RowItem: View {
    let row: RowView
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        // The largest text has no room for two texts side by side.
        let line =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xsmall))
            : AnyLayout(HStackLayout(spacing: Spacing.small))
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            line {
                Text(row.title).font(TypeScale.body).frame(maxWidth: .infinity, alignment: .leading)
                if let status = row.status {
                    StatusMark(severity: status, word: row.value)
                } else if let value = row.value {
                    Text(value).font(TypeScale.body).foregroundStyle(Palette.muted)
                }
            }
            if let detail = row.detail { Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted) }
            if let bar = row.bar, let color = Palette.chart.first {
                BarTrack(start: bar.start, end: bar.end, color: color).accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, Spacing.small)
        .contentShape(Rectangle())
    }
}

/// Everything there is to say about a row.
private struct DetailsView: View {
    let row: RowView
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(row.fields.enumerated()), id: \.offset) { _, field in
                    VStack(alignment: .leading, spacing: Spacing.xsmall) {
                        Text(field.label).font(TypeScale.caption).foregroundStyle(Palette.muted)
                        Text(field.value).font(TypeScale.body).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Palette.surface)
                }
            }
            .screenBackground()
            .navigationTitle(row.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }
                }
            }
        }
        .foregroundStyle(Palette.ink)
        .tint(Palette.brand)
    }
}

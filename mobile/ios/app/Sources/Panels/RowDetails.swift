import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// Everything there is to say about a row.
struct RowDetails: View {
    let row: RowView
    var link: MapLink?
    var openLink: (MapLink, _ title: String) -> Void = { _, _ in }

    var body: some View {
        List {
            ForEach(Array(row.fields.enumerated()), id: \.offset) { _, field in
                VStack(alignment: .leading, spacing: Spacing.xsmall) {
                    Text(field.label).font(TypeScale.caption).foregroundStyle(Palette.muted)
                    Text(field.value).font(TypeScale.body).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                .listRowBackground(Palette.surface)
            }
            if let link {
                Button(link.label) { openLink(link, row.title) }
                    .foregroundStyle(Palette.brand)
                    .listRowBackground(Palette.surface)
            }
        }
        .screenBackground()
        .navigationTitle(row.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A sheet over a panel, with a button that closes it.
struct SheetView<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content()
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

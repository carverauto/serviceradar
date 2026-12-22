import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// What to do with the links of a map.
struct MapLinks {
    let canOpen: (MapLink) -> Bool
    let open: (MapLink, _ title: String) -> Void
}

/// Everything there is to say about a row.
struct RowDetails: View {
    let row: RowView
    var link: MapLink?
    var openLink: (MapLink, _ title: String) -> Void = { _, _ in }

    var body: some View {
        List {
            FieldRows(fields: row.fields).listRowBackground(Palette.surface)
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

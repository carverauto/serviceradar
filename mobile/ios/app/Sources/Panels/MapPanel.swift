import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarMap
import SwiftUI

/// A row of a map that the user wants to know more about. It stays as it was when new rows arrive.
private struct ChosenRow: Identifiable, Hashable {
    let layer: MapView.Layer
    let index: Int

    var id: String { "\(layer.id) \(index)" }

    static func == (left: ChosenRow, right: ChosenRow) -> Bool { left.id == right.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A map, and the same rows in a list for those who cannot see the map or find it too crowded.
struct MapPanel: View {
    let title: String
    let map: MapView
    let basemap: Basemap?
    let links: MapLinks
    @Environment(\.verticalSizeClass) private var height
    @State private var isListOpen = false
    @State private var chosen: ChosenRow?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            MapWindow(map: map, basemap: basemap) { chosen = $0 }
                // The page must stay reachable around the map on a phone that lies on its side.
                .frame(minHeight: height == .compact ? 200 : 320, maxHeight: .infinity)
            Text("Use two fingers to move the map.").font(TypeScale.caption).foregroundStyle(Palette.muted)
            Button("Show as list") { isListOpen = true }.foregroundStyle(Palette.brand)
        }
        .sheet(item: $chosen) { row in
            SheetView { details(row) }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isListOpen) {
            SheetView { MapRowList(title: title, layers: map.listed, details: details) }
        }
    }

    private func details(_ chosen: ChosenRow) -> RowDetails {
        RowDetails(row: chosen.layer.row(chosen.index), link: link(chosen)) { link, title in
            self.chosen = nil
            isListOpen = false
            links.open(link, title)
        }
    }

    /// Nil when the row leads nowhere, or to something the user may not see.
    private func link(_ chosen: ChosenRow) -> MapLink? {
        chosen.layer.link(chosen.index).flatMap { links.canOpen($0) ? $0 : nil }
    }
}

/// The map while any part of it is on the screen, because it takes much memory.
private struct MapWindow: View {
    let map: MapView
    let basemap: Basemap?
    let choose: (ChosenRow) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var isVisible = false

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack(alignment: .bottomTrailing) {
            Palette.subtle
            if isVisible {
                LayerMap(
                    layers: map.layers.map(\.drawn), camera: map.camera, palette: isDark ? .dark : .light,
                    tiles: basemap?.tiles(isDark: isDark)
                ) { rows, index in
                    if let layer = map.layer(rows) { choose(ChosenRow(layer: layer, index: index)) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: map.description))
            }
            if let basemap {
                Text(basemap.attribution)
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.muted)
                    .padding(.horizontal, Spacing.xsmall)
                    .background(Palette.surface)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.small))
        // Land has the color of the card.
        .overlay { RoundedRectangle(cornerRadius: Radius.small).strokeBorder(Palette.line).allowsHitTesting(false) }
        .onGeometryChange(for: Bool.self) { window in
            guard let page = window.bounds(of: .scrollView) else { return true }
            return page.intersects(CGRect(origin: .zero, size: window.size))
        } action: {
            isVisible = $0
        }
    }
}

private struct MapRowList: View {
    let title: String
    let layers: [MapView.Layer]
    let details: (ChosenRow) -> RowDetails

    var body: some View {
        List {
            ForEach(layers) { layer in
                Section {
                    ForEach(0..<layer.count, id: \.self) { index in item(ChosenRow(layer: layer, index: index)) }
                        .listRowBackground(Palette.surface)
                } header: {
                    Text(verbatim: "\(layer.title) (\(layer.count))")
                }
            }
        }
        .screenBackground()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: ChosenRow.self) { details($0) }
    }

    @ViewBuilder private func item(_ chosen: ChosenRow) -> some View {
        let details = details(chosen)
        let row = details.row
        if row.fields.isEmpty, details.link == nil {
            RowItem(row: row).accessibilityElement(children: .combine)
        } else {
            NavigationLink(value: chosen) { RowItem(row: row) }
        }
    }
}

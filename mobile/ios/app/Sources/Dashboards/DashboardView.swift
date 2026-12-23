import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A dashboard, or why it is not here. `name` is the installation's.
struct DashboardView: View {
    let screen: DashboardScreen
    let name: String
    let setFavorite: (Bool) -> Void
    let openPage: (String) -> Void
    let links: MapLinks
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        content
            .task { screen.load() }
            .navigationTitle(screen.title)
            // On an iPad the tabs take the place of a small title.
            .navigationBarTitleDisplayMode(width == .regular ? .large : .inline)
            .toolbar {
                if let isFavorite = screen.isFavorite {
                    ToolbarItem(placement: .topBarTrailing) {
                        FavoriteButton(title: screen.title, isFavorite: isFavorite, change: setFavorite)
                    }
                }
            }
    }

    @ViewBuilder private var content: some View {
        if let open = screen.open {
            DashboardPanels(
                open: open, fullDashboard: screen.fullDashboard, name: name, openPage: openPage, links: links
            )
            // Another one when somebody changed the dashboard.
            .id(ObjectIdentifier(open))
        } else if let failure = screen.failure {
            MessageView(
                title: screen.title, message: failure.message(for: name)
            ) {
                Button("Try again") { screen.load() }.foregroundStyle(Palette.brand)
                if let page = screen.fullDashboard {
                    Button("Open full dashboard") { openPage(page) }.foregroundStyle(Palette.brand)
                }
            }
        } else {
            ProgressView()
                .accessibilityLabel("Loading")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
        }
    }
}

private struct DashboardPanels: View {
    let open: OpenDashboard
    let fullDashboard: String?
    let name: String
    let openPage: (String) -> Void
    let links: MapLinks
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageSide) private var side
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    private var dashboard: Dashboard { open.dashboard }

    var body: some View {
        let formats = Formats(timeZone: timeZone, locale: locale)
        ScrollView {
            // Lazy, so that a long dashboard draws only what is on the screen.
            LazyVStack(alignment: .leading, spacing: Spacing.medium) {
                header
                if width == .regular, !textSize.isAccessibilitySize { grid(formats) } else { column(formats) }
            }
            .padding(.horizontal, side)
            .padding(.vertical, Spacing.medium)
        }
        .background(Palette.canvas)
        .fullWidth()
        // Each panel shows its own progress too.
        .refreshable { await open.reload() }
        .task(id: scenePhase == .background) {
            if scenePhase != .background { await open.keepFresh() }
        }
        .onDisappear { open.dropMaps() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            if let description = dashboard.description, !description.isEmpty {
                Text(description).font(TypeScale.body).foregroundStyle(Palette.muted)
            }
            if let fullDashboard {
                Button {
                    openPage(fullDashboard)
                } label: {
                    // Outside of the label the button would center its lines.
                    Text("Open full dashboard").multilineTextAlignment(.leading)
                }
                .foregroundStyle(Palette.brand)
            }
            DashboardInputs(open: open)
            if dashboard.panels.isEmpty {
                Text("This dashboard has no panels.").foregroundStyle(Palette.muted)
            }
        }
    }

    private func grid(_ formats: Formats) -> some View {
        let panels = dashboard.panels.tabletGrid
        return PanelGrid(layouts: panels.map(\.layout)) {
            ForEach(panels, id: \.id) { card($0, formats) }
        }
    }

    private func column(_ formats: Formats) -> some View {
        ForEach(Array(dashboard.panels.phoneRows.enumerated()), id: \.offset) { _, row in
            // Two values do not fit side by side with very large text.
            if textSize.isAccessibilitySize {
                VStack(spacing: Spacing.medium) { cards(row, formats) }
            } else {
                HStack(alignment: .top, spacing: Spacing.medium) { cards(row, formats) }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func cards(_ row: [Panel], _ formats: Formats) -> some View {
        ForEach(row, id: \.id) { card($0, formats) }
    }

    private func card(_ panel: Panel, _ formats: Formats) -> some View {
        PanelCard(
            title: panel.title, basemap: dashboard.basemap,
            view: PanelView(open.states[panel.id], formats) { $0.message(for: name) },
            retry: { Task { await open.reload(panel) } },
            openInBrowser: { openPage(dashboard.webPath) }, links: links)
    }
}

import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// A device. Each section loads when the user gets to see it.
struct DeviceScreenView: View {
    let screen: DeviceScreen
    let place: Place
    private var reading = Reading()

    init(screen: DeviceScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let view = screen.identity.value.map { DeviceView($0, uid: screen.uid, reading.context) }
        let title = view?.title ?? (screen.title.isEmpty ? "Device" : screen.title)
        content(view, title: title)
            .whileVisible { await screen.keepFresh() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func content(_ view: DeviceView?, title: String) -> some View {
        if screen.identity.state == .failed(.notFound) {
            MessageView(title: title, message: APIError.notFound.message(for: place.name)) {}
        } else {
            List {
                state(view)
                Group {
                    ForEach(DeviceSection.visible(for: place.access), id: \.self) { section($0) }
                    if let view {
                        PageSection("Details") {
                            FieldRows(fields: view.fields)
                            PageRow(webPath: view.webPath, place: place)
                        }
                    }
                }
                .pageRows()
            }
            .screenBackground()
            .refreshable { await screen.refresh() }
        }
    }

    /// Whether the device answers, before anything else.
    private func state(_ view: DeviceView?) -> some View {
        Section {
            PartRows(part: screen.identity, name: place.name) { _ in
                if let view { DeviceState(view: view) }
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Palette.canvas)
        .listRowSeparator(.hidden)
        .listSectionSeparator(.hidden)
    }

    @ViewBuilder private func section(_ section: DeviceSection) -> some View {
        switch section {
        case .availability:
            PageSection(section.title) {
                PartRows(part: screen.availability, name: place.name, empty: "No changes in the last 7 days.") {
                    ForEach(RowPages.availability.rows($0, reading.context)) { row in
                        RowItem(row: row.row).accessibilityElement(children: .combine)
                    }
                }
            }
        case .alerts: alerts(section.title)
        case .usage: PageSection(section.title) { UsageRows(screen: screen, name: place.name) }
        case .interfaces: interfaces(section.title)
        case .cameras: cameras(section.title)
        case .links:
            PageSection(section.title) {
                ForEach(DeviceSection.linkedLists.filter(place.access.canSee), id: \.self) { list in
                    LinkRow(title: list.title) {
                        place.screens.openList(list, text: screen.query(for: list), in: place.tab)
                    }
                }
            }
        }
    }

    private func alerts(_ title: String) -> some View {
        PageSection(title) {
            PartRows(part: screen.alerts, name: place.name, empty: "No open alerts.") {
                ForEach(ExploreList.alerts.pages.rows($0, reading.context)) { row in
                    let alert = ServiceRadarExplore.Alert(row.source)
                    AlertLine(
                        alert: alert,
                        detail: alert.stateText(me: place.screens.board.state.access.email, reading.context),
                        context: reading.context, place: place
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            LinkRow(title: "All alerts") {
                place.screens.openList(.alerts, text: screen.query(for: .alerts), in: place.tab)
            }
        }
    }

    private func interfaces(_ title: String) -> some View {
        PageSection(title) {
            PartRows(part: screen.interfaces, name: place.name, empty: "No interfaces are known.") {
                let rows = RowPages.interfaces.rows($0, reading.context)
                ForEach(rows.prefix(RowView.first)) { row in
                    OpenRow(row: row.row) { place.screens.openInterface(row.source, of: screen.uid, in: place.tab) }
                }
                if rows.count > RowView.first {
                    LinkRow(title: "All interfaces") { place.screens.openInterfaces(of: screen.uid, in: place.tab) }
                }
            }
            // The next section shows nothing of itself before it knows a camera.
            .onAppear { screen.cameras.show() }
        }
    }

    @ViewBuilder private func cameras(_ title: String) -> some View {
        switch screen.cameras.state {
        case .loading, .empty: EmptyView()
        case .shown, .failed:
            PageSection(title) {
                PartRows(part: screen.cameras, name: place.name) {
                    ForEach(RowPages.cameras.rows($0, reading.context)) { row in
                        if place.access.cameras.canOpen {
                            OpenRow(row: row.row) { place.screens.openCamera(row, in: place.tab) }
                        } else {
                            RowItem(row: row.row).accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
    }
}

private struct DeviceState: View {
    let view: DeviceView
    @Environment(\.pageSide) private var side

    var body: some View {
        let isOffline = view.severity == .critical
        StateField(isOffline ? .criticalEdge : view.severity == .unknown ? .unknown : .plain) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if isOffline {
                    Image(systemName: "xmark.circle.fill").font(TypeScale.title).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(view.sentence).narrow(.bandTitle)
                    ForEach([view.place, view.note].compactMap(\.self), id: \.self) {
                        Text($0).font(TypeScale.body).foregroundStyle(Palette.muted)
                    }
                }
            }
            .foregroundStyle(isOffline ? Status.critical.foreground : Palette.ink)
            .padding(.horizontal, side)
            .padding(.top, Spacing.small)
            .accessibilityElement(children: .combine)
        }
    }
}

/// What the agent on the device measures, all in one time range.
private struct UsageRows: View {
    let screen: DeviceScreen
    let name: String
    private var reading = Reading()

    init(screen: DeviceScreen, name: String) {
        self.screen = screen
        self.name = name
    }

    var body: some View {
        TimeRow(time: screen.time) { screen.setTime($0) }
        if screen.hasNoUsage {
            Text("No agent metrics in this time range.").font(TypeScale.body).foregroundStyle(Palette.muted)
        }
        ForEach(UsageChart.allCases, id: \.self) { chart in
            let part = screen.usage(chart)
            if part.state != .empty {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    Text(chart.title).font(TypeScale.label).accessibilityAddTraits(.isHeader)
                    PartRows(part: part, name: name) { rows in
                        if let lines = chart.chart(rows, reading.formats) { LineChartView(chart: lines) }
                    }
                }
            }
        }
    }
}

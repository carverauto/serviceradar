import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// An interface of a device, and what goes through it.
struct InterfaceScreenView: View {
    let screen: InterfaceScreen
    let place: Place
    private var reading = Reading()

    private static let noTraffic = "No traffic data in this time range."

    init(screen: InterfaceScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let view = InterfaceView(screen.row, reading.context)
        List {
            Group {
                Section {
                    RowItem(row: view.summary).accessibilityElement(children: .combine)
                    FieldRows(fields: view.fields)
                }
                if let traffic = screen.traffic, place.access.canSee(.metrics) {
                    Section("Traffic") {
                        TimeMenu(time: screen.time) { screen.setTime($0) }
                            .buttonStyle(.bordered)
                            .font(TypeScale.label)
                        PartRows(part: traffic, name: place.name, empty: Self.noTraffic) { rows in
                            if let chart = TrafficChart.chart(rows, reading.formats) {
                                LineChartView(chart: chart)
                            } else {
                                Text(Self.noTraffic).font(TypeScale.body).foregroundStyle(Palette.muted)
                            }
                        }
                    }
                }
            }
            .listRowBackground(Palette.surface)
        }
        .screenBackground()
        .refreshable { await screen.traffic?.refresh() }
        .navigationTitle(view.summary.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// A port of a device: its state, its traffic, and what else is known about it.
struct InterfaceScreenView: View {
    let screen: InterfaceScreen
    let place: Place
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: InterfaceScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let context = reading.context
        let port = InterfaceView(screen.row, isOffline: screen.isOffline, context)
        TitledPage(port.name) {
            state(port)
            if let part = screen.traffic, let traffic = screen.trafficView(context), place.access.canSee(.metrics) {
                SectionHeader("Traffic")
                SegmentChoice(
                    "Traffic", Traffic.allCases.map { ($0, $0.title) },
                    chosen: Binding(get: { screen.direction }, set: { screen.choose($0) })
                )
                .padding(.horizontal, side)
                .padding(.bottom, Spacing.medium)
                .onAppear { part.show() }
                OverTime(
                    view: traffic, context: context, name: place.name, retry: part.retry,
                    chooseRange: { screen.choose($0) }, chooseMoment: { screen.choose(moment: $0) })
            }
            FactsSection(fields: port.fields)
        }
        .refreshable { await screen.traffic?.refresh() }
    }

    private func state(_ port: InterfaceView) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StandingSign(port.standing)
            VStack(alignment: .leading, spacing: 2) {
                Text(port.state).font(TypeScale.heading)
                    .foregroundStyle(port.standing == .down ? Status.critical.foreground : Palette.ink)
                ForEach([port.age, port.alias].compactMap(\.self), id: \.self) {
                    Text($0).font(TypeScale.body).foregroundStyle(Palette.muted)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, side)
        .padding(.top, 12)
    }
}

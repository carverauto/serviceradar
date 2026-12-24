import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// All ports of a device. The user came to look at one that works, so the page opens on those that are up.
struct PortsView: View {
    let screen: PortsScreen
    let place: Place
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: PortsScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let context = reading.context
        let section = screen.ports(context)
        let rest = section.value.flatMap { $0.isCut ? contents(of: $0, context) : nil }
        TitledPage(screen.title(context)) {
            switch section {
            case .shown(let ports): list(ports, rest, context)
            case .failed(let error):
                problem(error.message(for: place.name)) { screen.device.retry() }
            case .none: ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(.top, 60)
            }
        }
        .refreshable { await screen.refresh() }
        .whileVisible { await screen.keepFresh(place.access) }
        .notice(rest?.failure, retry: screen.retry)
    }

    /// Of the pages, for a device with more ports than its page asks for.
    private func contents(of ports: DevicePorts, _ context: RowContext) -> ListContents {
        screen.restContents(installation: place.name, empty: ports.emptyText(screen.choice), context)
    }

    @ViewBuilder private func list(_ ports: DevicePorts, _ rest: ListContents?, _ context: RowContext) -> some View {
        let choice = screen.choice
        if let caption = screen.caption(context) { text(caption, top: 4) }
        SegmentChoice(
            "Ports", PortChoice.allCases.map { ($0, ports.title(of: $0, context.formats)) },
            chosen: Binding(get: { choice }, set: { screen.choose($0) })
        )
        .padding(.horizontal, side)
        .padding(.top, Spacing.medium)
        if let note = screen.device.portsNote { problem(note, retry: screen.device.retry) }
        if let note = ports.note(choice) { text(note, top: Spacing.medium) }
        let groups = ports.groups(choice)
        if let rest {
            problem(rest.message, retry: rest.canRetry ? { screen.retry() } : nil)
        } else if groups.isEmpty {
            text(ports.emptyText(choice), top: Spacing.medium)
        }
        ForEach(groups) { group in
            if let title = group.title {
                SectionHeader(title) {
                    Text(context.formats.count(group.ports.count)).foregroundStyle(Palette.muted)
                }
            } else {
                Color.clear.frame(height: Spacing.small)
            }
            ForEach(group.ports.map { ListedPort(port: $0, choice: choice) }) { listed in
                PortRow(port: listed.port, showsNumber: true, namesState: ports.namesState(choice)) {
                    place.screens.openInterface(listed.port.row, of: screen.device, in: place.tab)
                }
            }
        }
        if screen.isWaitingForRest {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(.top, Spacing.medium)
        } else if rest?.hasMore == true {
            NextPage(list: screen.rest.results)
        }
    }

    private func text(_ text: String, top: CGFloat) -> some View {
        Text(text).font(TypeScale.body).foregroundStyle(Palette.muted)
            .padding(.horizontal, side)
            .padding(.top, top)
    }

    @ViewBuilder private func problem(_ text: String?, retry: (() -> Void)?) -> some View {
        if text != nil {
            VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: text, retry: retry) }
                .padding(.horizontal, side)
                .padding(.top, Spacing.medium)
        }
    }
}

/// A port under a choice. By the ID of the port alone, a list keeps the row as it was under the choice before.
private struct ListedPort: Identifiable {
    struct ID: Hashable {
        let port: String
        let choice: PortChoice
    }

    let port: DevicePort
    let choice: PortChoice
    var id: ID { ID(port: port.id, choice: choice) }
}

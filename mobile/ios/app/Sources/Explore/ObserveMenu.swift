import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// What the Observe tab starts with. A list that the installation cannot fill says why.
struct ObserveMenu: View {
    let place: Place

    var body: some View {
        List {
            ForEach(ObserveItem.menu(for: place.access), id: \.self) { row($0) }
                .listRowBackground(Palette.surface)
        }
        .screenBackground()
        .navigationTitle(place.tab.title)
    }

    private func row(_ item: ObserveItem) -> some View {
        let reason = reason(item)
        return Button {
            open(item)
        } label: {
            RowLabel(
                symbol: item.symbol, title: item.title, note: reason, ending: reason == nil ? "chevron.forward" : nil)
        }
        .disabled(reason != nil)
    }

    private func reason(_ item: ObserveItem) -> String? {
        if case .list(let list) = item, case .unavailable(let reason) = place.access.access(to: list) {
            reason
        } else {
            nil
        }
    }

    private func open(_ item: ObserveItem) {
        switch item {
        case .list(let list): place.screens.openList(list, in: place.tab)
        case .query: place.screens.openEditor(in: place.tab)
        case .savedQueries: place.screens.openSavedQueries(in: place.tab)
        }
    }
}

extension ObserveItem {
    fileprivate var symbol: String {
        switch self {
        case .list(let list): list.symbol
        case .query: "chevron.left.forwardslash.chevron.right"
        case .savedQueries: "bookmark"
        }
    }
}

extension ExploreList {
    fileprivate var symbol: String {
        switch self {
        case .devices: "server.rack"
        case .alerts: "bell"
        case .logs: "text.alignleft"
        case .events: "calendar"
        case .traces: "point.3.connected.trianglepath.dotted"
        case .metrics: "chart.xyaxis.line"
        case .flows: "arrow.left.arrow.right"
        }
    }
}

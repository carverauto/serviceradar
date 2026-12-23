import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// Dashboards, and all data that the user may ask for.
struct ExploreView: View {
    let folder: FolderScreen
    let place: Place
    let actions: CatalogActions

    var body: some View {
        List {
            PageTitle("Explore").pageRows().listRowSeparator(.hidden)
            switch place.screens.dashboards {
            case .available: dashboards
            case .unavailable(let reason):
                PageSection("Dashboards") { Text(reason).font(TypeScale.detail).foregroundStyle(Palette.muted) }
                    .pageRows()
            case .hidden: EmptyView()
            }
            PageSection("Data") {
                ForEach(ObserveItem.menu(for: place.access), id: \.self) { row($0) }
            }
            .pageRows()
        }
        .screenBackground()
        .refreshable { if place.screens.dashboards == .available { await folder.list.refresh() } }
        .task { if place.screens.dashboards == .available { await folder.load() } }
        .firstPage("Explore")
    }

    // MARK: Dashboards

    @ViewBuilder private var dashboards: some View {
        let view = folder.favorites(installation: place.name)
        Button {
            place.screens.openSearch(in: place.tab)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                Text("Search dashboards").font(TypeScale.body).lineLimit(1).minimumScaleFactor(0.4)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Palette.muted)
            .padding(.horizontal, Spacing.medium)
            .frame(minHeight: 50)
            .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pageRows()
        .listRowSeparator(.hidden)
        PageSection("Dashboards") {
            if let home = place.screens.homeDashboard {
                Button {
                    place.screens.openHomeDashboard(in: place.tab)
                } label: {
                    RowLabel(
                        symbol: "house", title: home.title, note: "Your home dashboard", ending: "chevron.forward")
                }
            }
            ForEach(view.sections.flatMap(\.rows).filter { !isHome($0) }) { row in
                CatalogRow(row: row, actions: actions)
            }
            if view.hasMore { NextPage(list: folder.list) }
            if let message = view.message, place.screens.homeDashboard == nil || view.canRetry {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    Problem(text: message, retry: view.canRetry ? { Task { await folder.list.retry() } } : nil)
                }
            }
            Button {
                actions.openFolder(nil, "")
            } label: {
                RowLabel(symbol: "folder", title: "All dashboards", ending: "chevron.forward")
            }
        }
        .pageRows()
    }

    /// It has its own row above.
    private func isHome(_ row: CatalogView.Row) -> Bool {
        guard case .dashboard(let entry) = row.item, let home = place.screens.homeDashboard else { return false }
        return entry.id == home.id && entry.type == home.type
    }

    // MARK: Data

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

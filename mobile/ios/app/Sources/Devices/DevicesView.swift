import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The tab Devices: how each site is, and the devices that are online, offline or all of them. With a search or a filter
/// it is a list.
struct DevicesView: View {
    let screen: DevicesScreen
    let place: Place
    @State private var isSearching = false

    private var list: ListScreen { screen.list }
    private var showsSearch: Bool { isSearching || !screen.isOverview }

    var body: some View {
        page
            .whileVisible { await screen.keepFresh() }
            .firstPage("Devices") {
                if !screen.isEmpty { buttons }
            }
    }

    @ViewBuilder private var buttons: some View {
        Button(showsSearch ? "Close search" : "Search", systemImage: showsSearch ? "xmark" : "magnifyingglass") {
            let closes = showsSearch
            if closes, !screen.isOverview { list.resetFilters() }
            isSearching = !closes
        }
        filters
    }

    @ViewBuilder private var page: some View {
        if list.query == nil {
            ListRows(screen: list, place: place, isFirst: true)
        } else {
            DevicesPage(screen: screen, place: place, showsSearch: showsSearch, startsTyping: isSearching)
        }
    }

    private var filters: some View {
        Menu {
            if let query = list.query {
                FilterPickers(groups: list.list.groups) {
                    query.choices[$0.title]
                } choose: {
                    list.choose($0, in: $1.title)
                }
            }
            Button("Edit query", systemImage: "chevron.left.forwardslash.chevron.right") {
                place.screens.openEditor(screen.text, in: place.tab)
            }
        } label: {
            Label("Filter", systemImage: "slider.horizontal.3")
        }
    }
}

private struct DevicesPage: View {
    let screen: DevicesScreen
    let place: Place
    let showsSearch: Bool
    let startsTyping: Bool
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: DevicesScreen, place: Place, showsSearch: Bool, startsTyping: Bool) {
        self.screen = screen
        self.place = place
        self.showsSearch = showsSearch
        self.startsTyping = startsTyping
    }

    var body: some View {
        let context = reading.context
        let contents = screen.contents(installation: place.name, context)
        let retry: (() -> Void)? = contents.canRetry ? { Task { await screen.retry() } } : nil
        let isEmpty = screen.isEmpty
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                PageTitle("Devices").padding(.horizontal, side)
                if showsSearch { search }
                if let tally = screen.tally { DeviceSites(screen: screen, tally: tally, formats: context.formats) }
                segments(context.formats)
                if isEmpty {
                    noDevices
                } else if let message = contents.message {
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Problem(text: message, retry: retry)
                        if contents.canEdit {
                            LinkRow(title: "Edit query") { place.screens.openEditor(screen.text, in: place.tab) }
                        }
                    }
                    .padding(.horizontal, side)
                    .padding(.top, Spacing.large)
                }
                groups(context)
                if contents.hasMore { NextPage(list: screen.list.rows.results).padding(.vertical, Spacing.medium) }
                ForEach(contents.notes, id: \.self) { note in
                    Text(note).font(TypeScale.caption).foregroundStyle(Palette.muted)
                        .padding(.horizontal, side)
                        .padding(.top, Spacing.medium)
                }
            }
            .padding(.bottom, Spacing.large)
        }
        .scrollsToSearch(showsSearch)
        .background(Palette.canvas)
        .fullWidth()
        .opensFirst(screen.groups(context)?.first?.rows.first, place) { row in
            place.screens.openDevice(row, in: place.tab)
        }
        .overlay { if contents.isLoading { ProgressView().accessibilityLabel("Loading") } }
        .refreshable { await screen.refresh() }
        .notice(contents.failure, retry: retry)
    }

    /// As Home has it.
    @ViewBuilder private var noDevices: some View {
        Verdict("No devices yet", detail: "Open \(place.name) on a computer to add the first ones.", size: .page)
        ButtonRow {
            Button {
                Task { await screen.refresh() }
            } label: {
                Label("Check again", systemImage: "arrow.clockwise")
            }
            .buttonStyle(PillStyle(.second, isBusy: screen.isAsking))
        }
        .padding(.horizontal, side)
        .padding(.top, 18)
        WaysToAddDevices()
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 12) {
            ListSearch(screen: screen.list, startsTyping: startsTyping)
            SearchNote(screen: screen.list)
            if let query = screen.list.query { ListFilters(screen: screen.list, query: query) }
        }
        .padding(.horizontal, side)
        .padding(.vertical, Spacing.small)
    }

    /// Nothing when there is nothing to choose from.
    @ViewBuilder private func segments(_ formats: Formats) -> some View {
        let segments = screen.segments(formats)
        if !segments.isEmpty {
            SegmentChoice(
                "Devices", segments, chosen: Binding(get: { screen.segment }, set: { screen.open($0) })
            )
            .padding(.horizontal, side)
            .padding(.top, Spacing.medium)
        }
    }

    @ViewBuilder private func groups(_ context: RowContext) -> some View {
        ForEach(screen.groups(context) ?? []) { group in
            if let title = group.title { SectionHeader(title) } else { Color.clear.frame(height: Spacing.small) }
            ForEach(group.rows) { row in
                DeviceRowView(row: row, isLast: row.id == group.rows.last?.id, isChosen: isOpen(row)) {
                    place.openFromList { place.screens.openDevice(row, in: place.tab) }
                }
            }
        }
    }

    /// It stands beside the list.
    private func isOpen(_ row: DeviceRow) -> Bool {
        guard place.isBesideDetail, case .device(let device)? = place.screens.path(of: place.tab).first else {
            return false
        }
        return device.uid == row.source.key
    }
}

/// A device in the list: what it is, and since when it is as it is.
private struct DeviceRowView: View {
    let row: DeviceRow
    let isLast: Bool
    let isChosen: Bool
    let open: () -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Button(action: open) {
            Group {
                if textSize.isAccessibilitySize { stacked } else { line }
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(Palette.ink)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .overlay(alignment: .bottom) {
                if !isLast {
                    Palette.line.frame(height: 0.5).padding(.leading, textSize.isAccessibilitySize ? 0 : 42)
                }
            }
            .padding(.horizontal, side)
            .background(isChosen ? Palette.selected : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var line: some View {
        HStack(spacing: 12) {
            DeviceGlyph(type: row.type, standing: row.standing, hasSign: row.namesState || row.standing != .online)
            VStack(alignment: .leading, spacing: 2) {
                NameText(row.name).font(TypeScale.heading)
                if let detail = row.detail {
                    Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text(row.value).font(TypeScale.heading.monospacedDigit())
                if let below = row.below {
                    Text(below).font(TypeScale.caption.monospacedDigit()).foregroundStyle(Palette.muted)
                }
            }
            .fixedSize()
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                StandingSign(standing: row.standing)
                NameText(row.name).font(TypeScale.heading)
            }
            if let detail = row.detail { Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted) }
            Text([row.value, row.below].compactMap(\.self).joined(separator: ", ")).font(TypeScale.detail)
        }
    }
}

import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The cameras with their stills. Those that are not online stand first.
struct CamerasView: View {
    let screen: CameraListScreen
    let place: Place
    @State private var isSearching = false

    var body: some View {
        CameraGrid(
            screen: screen, place: place, showsSearch: isSearching || screen.isSearched, startsTyping: isSearching
        )
        .pictureSides()
        .background(Palette.canvas)
        .fullWidth()
        .whileVisible { await screen.keepFresh() }
        .modifier(CamerasTitle(screen: screen, isHome: place.tab == .home, isSearching: $isSearching))
    }
}

private struct CamerasTitle: ViewModifier {
    let screen: CameraListScreen
    let isHome: Bool
    @Binding var isSearching: Bool

    func body(content: Content) -> some View {
        if isHome {
            content.navigationTitle("Home").navigationBarTitleDisplayMode(.inline)
        } else {
            content.firstPage("Cameras") {
                if !screen.isEmpty { buttons }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        let closes = isSearching || screen.isSearched
        Button(closes ? "Close search" : "Search", systemImage: closes ? "xmark" : "magnifyingglass") {
            if closes { screen.clear() }
            isSearching = !closes
        }
        Menu {
            FilterPickers(groups: screen.groups) {
                screen.query.choice(in: $0.title)
            } choose: {
                screen.choose($0 == $1.none ? nil : $0, in: $1.title)
            }
        } label: {
            Label("Filter", systemImage: "slider.horizontal.3")
        }
    }
}

/// Apart from the tiles, so that typing does not build them again.
private struct CameraSearch: View {
    @Bindable var screen: CameraListScreen
    let startsTyping: Bool

    var body: some View {
        SearchField(prompt: CameraQuery.searchPrompt, text: $screen.searchText, startsTyping: startsTyping)
    }
}

private struct CameraGrid: View {
    let screen: CameraListScreen
    let place: Place
    let showsSearch: Bool
    let startsTyping: Bool
    /// So many cameras that are not online stand before the pictures. A few more make no difference.
    private static let fewNotOnline = 4
    @State private var showsAllNotOnline = false
    @State private var sight = Sight()
    /// What a name and a state need.
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 160
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.pageSide) private var side
    @Environment(\.isTablet) private var isTablet
    private var reading = Reading()

    init(screen: CameraListScreen, place: Place, showsSearch: Bool, startsTyping: Bool) {
        self.screen = screen
        self.place = place
        self.showsSearch = showsSearch
        self.startsTyping = startsTyping
    }

    private var isHome: Bool { place.tab == .home }

    /// The largest text has room for one tile in a line.
    private var column: GridItem {
        GridItem(
            textSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: isHome && isTablet ? 300 : tileWidth),
            spacing: 3, alignment: .top)
    }

    /// The camera that is open beside the list.
    private var opened: String? {
        guard place.isBesideDetail, case .camera(let camera)? = place.screens.path(of: place.tab).first else {
            return nil
        }
        return camera.id
    }

    var body: some View {
        let context = reading.context
        let contents = screen.contents(installation: place.name, isHome: isHome, context)
        let retry: (() -> Void)? = contents.canRetry ? { Task { await screen.retry() } } : nil
        let count = min(screen.notOnlineCount(context), contents.rows.count)
        let isFolded = count > Self.fewNotOnline + 2 && !showsAllNotOnline
        let notOnline = contents.rows.prefix(isFolded ? Self.fewNotOnline : count)
        let others = contents.rows.dropFirst(count)
        // One picture is worth more than its share. It is of a camera that can show something.
        let first = !isHome && screen.query.isPlain ? others.first { $0.row.status == .ok } : nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                head(contents, context)
                if screen.isEmpty {
                    Verdict("No cameras yet", detail: CameraListScreen.wayToAdd(place.name), size: .page)
                } else if let message = contents.message {
                    VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: message, retry: retry) }
                        .padding(.horizontal, side)
                        .padding(.top, Spacing.medium)
                }
                if isHome, isTablet, !textSize.isAccessibilitySize {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 0) {
                        ForEach(notOnline) { tile($0, .row, context) }
                    }
                } else {
                    ForEach(notOnline) { tile($0, .row, context) }
                }
                if isFolded {
                    Button("All \(context.formats.count(screen.notOnline ?? count)) that are not online") {
                        showsAllNotOnline = true
                    }
                    .font(TypeScale.label)
                    .foregroundStyle(Palette.brand)
                    .frame(minHeight: 48)
                    .padding(.horizontal, side)
                } else if let more = screen.moreNotOnline(context) {
                    Button(more) { screen.showNotOnline() }
                        .font(TypeScale.label)
                        .foregroundStyle(Palette.brand)
                        .frame(minHeight: 48)
                        .padding(.horizontal, side)
                }
                if count > 0, !others.isEmpty {
                    SectionHeader(screen.online.map { "Online \(context.formats.count($0))" } ?? "Online")
                }
                if let first { tile(first, .large, context) }
                LazyVGrid(columns: [column], alignment: .leading, spacing: 0) {
                    ForEach(others.filter { $0.id != first?.id }) { tile($0, .small, context) }
                }
                if contents.hasMore { NextPage(list: screen.rows.results).padding(.vertical, Spacing.medium) }
            }
            .padding(.bottom, Spacing.medium)
            .environment(\.isFieldBehindBar, !isTablet)
        }
        .scrollsToSearch(showsSearch)
        .overlay {
            if contents.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await screen.refresh() }
        .notice(contents.failure, retry: retry)
        .opensFirst(screen.isAsking ? nil : first ?? contents.rows.first, place) { open($0) }
    }

    @ViewBuilder private func head(_ contents: ListContents, _ context: RowContext) -> some View {
        if isHome {
            if isTablet { TabletHeader(place: place) }
            state(contents, context)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                PageTitle("Cameras")
                if showsSearch {
                    CameraSearch(screen: screen, startsTyping: startsTyping)
                    CameraFilters(screen: screen)
                } else if let sentence = screen.sentence(context) {
                    Text(sentence).font(TypeScale.body).foregroundStyle(Palette.muted)
                }
                notes(contents)
            }
            .padding(.horizontal, side)
            .padding(.top, isTablet ? 0 : Spacing.xsmall)
            .padding(.bottom, 12)
        }
    }

    /// Home of a user who sees nothing else.
    @ViewBuilder private func state(_ contents: ListContents, _ context: RowContext) -> some View {
        let field = HomeField(
            place.screens.board.state, name: place.name, cameras: screen.sentence(context), context)
        if let title = field.title {
            let states = contents.rows.map(\.row.status)
            StateField(
                states.contains(.critical) ? .criticalEdge : states.allSatisfy { $0 == .ok } ? .plain : .warningEdge
            ) {
                Verdict(title, detail: field.detail ?? "", size: .small)
            }
            .padding(.bottom, states.first == .ok ? 0 : 6)
        }
    }

    @ViewBuilder private func notes(_ contents: ListContents) -> some View {
        let notes = contents.notes
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.xsmall) { ForEach(notes, id: \.self) { Text($0) } }
                .font(TypeScale.caption)
                .foregroundStyle(Palette.muted)
        }
    }

    private func tile(_ row: ExploreRow, _ shape: CameraTile.Shape, _ context: RowContext) -> some View {
        // The largest text has no room beside a picture.
        let shape = shape == .row && textSize.isAccessibilitySize ? .large : shape
        return CameraTile(
            row: row.row, state: CameraState(row.source, context), still: screen.still(of: row), shape: shape,
            isOpen: opened != nil && row.key == opened
        ) { open(row) }
        .onAppear {
            if let camera = row.key { sight.cameras.append(camera) }
            screen.see(sight.cameras)
        }
        .onDisappear {
            if let index = sight.cameras.firstIndex(where: { $0 == row.key }) { sight.cameras.remove(at: index) }
            screen.see(sight.cameras)
        }
    }

    private func open(_ row: ExploreRow) {
        place.openFromList { place.screens.openCamera(row, in: place.tab) }
    }
}

/// The cameras whose tiles are in sight. A change of them is no reason to draw anything again.
@MainActor private final class Sight {
    var cameras: [String] = []
}

private struct CameraFilters: View {
    let screen: CameraListScreen

    var body: some View {
        FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
            ForEach(screen.groups.filter { !$0.choices.isEmpty }, id: \.title) { group in
                ChoiceMenu(
                    name: group.title, choices: [group.none] + group.choices.map(\.title), text: { $0 },
                    chosen: Binding(
                        get: { screen.query.choice(in: group.title) ?? group.none },
                        set: { screen.choose($0 == group.none ? nil : $0, in: group.title) }),
                    none: group.none)
            }
        }
        .buttonStyle(.chip)
        .font(TypeScale.label)
    }
}

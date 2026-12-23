import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The cameras with their stills. A tablet has room for one of them next to the list.
struct CamerasView: View {
    /// The part of the width that a camera gets next to the list.
    private static let cameraWidth: CGFloat = 0.6

    let screen: CameraListScreen
    /// Nil on a phone, where a camera is a screen of its own.
    let opened: CameraScreen?
    let place: Place

    var body: some View {
        HStack(spacing: 0) {
            CameraGrid(screen: screen, opened: opened?.id, place: place).pictureSides().pageSides()
            if let opened {
                Rectangle().fill(Palette.line).frame(width: 1).accessibilityHidden(true)
                CameraView(screen: opened, place: place)
                    .pictureSides()
                    .pageSides()
                    .id(opened)
                    .containerRelativeFrame(.horizontal) { width, _ in width * Self.cameraWidth }
            }
        }
        .background(Palette.canvas)
        .fullWidth()
        .whileVisible { await screen.keepFresh() }
        .modifier(CamerasTitle(isHome: place.tab == .home))
        .toolbar {
            if opened != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close camera", systemImage: "xmark") { place.screens.setPath([], of: place.tab) }
                }
            }
        }
    }
}

private struct CamerasTitle: ViewModifier {
    let isHome: Bool

    func body(content: Content) -> some View {
        if isHome {
            content.navigationTitle("Home").navigationBarTitleDisplayMode(.inline)
        } else {
            content.firstPage("Cameras")
        }
    }
}

/// Apart from the tiles, so that typing does not build them again.
private struct CameraSearch: View {
    @Bindable var screen: CameraListScreen

    var body: some View { SearchField(prompt: CameraQuery.searchPrompt, text: $screen.searchText) }
}

private struct CameraGrid: View {
    let screen: CameraListScreen
    let opened: String?
    let place: Place
    @State private var sight = Sight()
    /// What a name and a state need.
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 160
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.pageSide) private var side
    @Environment(\.isTablet) private var isTablet
    private var reading = Reading()
    private var captions = StillCaptions()

    init(screen: CameraListScreen, opened: String?, place: Place) {
        self.screen = screen
        self.opened = opened
        self.place = place
    }

    /// The largest text has room for one tile in a line.
    private var column: GridItem {
        GridItem(
            textSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: isTablet ? tileWidth * 1.4 : tileWidth),
            spacing: 2,
            alignment: .top)
    }

    var body: some View {
        let contents = screen.contents(
            installation: place.name, faultsFirst: place.tab == .home, reading.context)
        let retry: (() -> Void)? = contents.canRetry ? { Task { await screen.rows.retry() } } : nil
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                if place.tab == .home {
                    VStack(alignment: .leading, spacing: 0) {
                        if isTablet { TabletHeader(place: place) }
                        state(contents)
                    }
                } else {
                    choices(contents)
                }
                if let message = contents.message {
                    VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: message, retry: retry) }
                        .padding(.horizontal, side)
                }
                LazyVGrid(columns: [column], alignment: .leading, spacing: Spacing.medium) {
                    Section {
                        ForEach(contents.rows) { tile($0) }
                    } footer: {
                        if contents.hasMore { NextPage(list: screen.rows.results) }
                    }
                }
                // Only the outer tiles need the room beside the camera of a phone on its side.
                .padding(.horizontal, max(0, side - Spacing.wideSide))
                .environment(\.pageSide, min(side, Spacing.wideSide))
            }
            .padding(.bottom, Spacing.medium)
            .environment(\.isFieldBehindBar, !isTablet)
        }
        .overlay {
            if contents.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await screen.rows.refresh() }
        .notice(contents.failure, retry: retry)
    }

    /// Home of a user who sees nothing else.
    @ViewBuilder private func state(_ contents: ListContents) -> some View {
        let field = HomeField(
            place.screens.board.state, name: place.name, cameras: (contents.rows, contents.hasMore), reading.context)
        if let title = field.title {
            let states = contents.rows.map(\.row.status)
            StateField(
                states.contains(.critical) ? .criticalEdge : states.allSatisfy { $0 == .ok } ? .plain : .warningEdge
            ) {
                Verdict(title, detail: field.detail ?? "", size: .small)
            }
            .padding(.bottom, -Spacing.medium)
        }
    }

    private func choices(_ contents: ListContents) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            PageTitle("Cameras")
            CameraSearch(screen: screen)
            CameraFilters(screen: screen)
            notes(contents)
        }
        .padding(.horizontal, side)
        .padding(.top, Spacing.small)
    }

    private func notes(_ contents: ListContents) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            if let age = contents.age { Text(age) }
            ForEach(contents.notes, id: \.self) { Text($0) }
        }
        .font(TypeScale.caption)
        .foregroundStyle(Palette.muted)
    }

    private func tile(_ row: ExploreRow) -> some View {
        let still = screen.still(of: row)
        return CameraTile(
            row: row.row, still: still, caption: captions.caption(of: still),
            isOpen: opened != nil && row.key == opened
        ) { open(row) }
        .onAppear {
            if let camera = row.key { sight.cameras.append(camera) }
            screen.see(sight.cameras)
        }
        .onDisappear {
            sight.cameras.removeAll { $0 == row.key }
            screen.see(sight.cameras)
        }
    }

    private func open(_ row: ExploreRow) {
        guard opened == nil || row.key != opened else { return }
        // It takes the place of the one that is open.
        if opened != nil { place.screens.setPath([], of: place.tab) }
        place.screens.openCamera(row, in: place.tab)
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

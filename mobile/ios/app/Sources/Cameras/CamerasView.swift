import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// The cameras with their stills. A tablet has room for one of them next to the list.
struct CamerasView: View {
    /// The part of the width that a camera gets next to the list.
    private static let cameraWidth: CGFloat = 0.6

    @Bindable var screen: CameraListScreen
    /// Nil on a phone, where a camera is a screen of its own.
    let opened: CameraScreen?
    let place: Place

    var body: some View {
        HStack(spacing: 0) {
            CameraGrid(screen: screen, opened: opened?.id, place: place)
            if let opened {
                Rectangle().fill(Palette.line).frame(width: 1).accessibilityHidden(true)
                CameraView(screen: opened, place: place)
                    .id(opened)
                    .containerRelativeFrame(.horizontal) { width, _ in width * Self.cameraWidth }
            }
        }
        .background(Palette.canvas)
        .searchable(
            text: $screen.searchText, placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(CameraQuery.searchPrompt)
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .whileVisible { await screen.keepFresh() }
        .navigationTitle(place.tab.title)
        .toolbar {
            if opened != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close camera", systemImage: "xmark") { place.screens.setPath([], of: place.tab) }
                }
            }
        }
    }
}

/// Apart from the search field, so that typing does not build the tiles again.
private struct CameraGrid: View {
    let screen: CameraListScreen
    let opened: String?
    let place: Place
    @State private var sight = Sight()
    /// What a name and a state need.
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 160
    @Environment(\.dynamicTypeSize) private var textSize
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
            textSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: tileWidth), spacing: Spacing.medium,
            alignment: .top)
    }

    var body: some View {
        let contents = screen.contents(installation: place.name, reading.context)
        let retry: (() -> Void)? = contents.canRetry ? { Task { await screen.rows.retry() } } : nil
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                CameraFilters(screen: screen)
                notes(contents)
                if let message = contents.message { Problem(text: message, retry: retry) }
                LazyVGrid(columns: [column], alignment: .leading, spacing: Spacing.medium) {
                    Section {
                        ForEach(contents.rows) { tile($0) }
                    } footer: {
                        if contents.hasMore { NextPage(list: screen.rows.results) }
                    }
                }
            }
            .padding(Spacing.medium)
        }
        .overlay {
            if contents.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await screen.rows.refresh() }
        .notice(contents.failure, retry: retry)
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
        .buttonStyle(.bordered)
        .font(TypeScale.label)
    }
}

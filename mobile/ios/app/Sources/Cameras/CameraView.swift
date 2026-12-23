import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The picture of a camera, live or recorded, and the day of its recordings below it.
struct CameraView: View {
    let screen: CameraScreen
    let place: Place
    /// Where a finger is on the timeline.
    @State private var finger: Date?
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.isTablet) private var isTablet
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var reading = Reading()

    init(screen: CameraScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    private var webPath: String? { webPagePath("/cameras", screen.id) }

    var body: some View {
        GeometryReader { space in
            if isOnlyPicture { onlyPicture } else { page(in: space.size) }
        }
        .background(isOnlyPicture ? Color.black : Palette.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if screen.part == .recordings, let recordings = screen.recordings, recordings.timeline.value != nil {
                RecordingBar(recordings: recordings).dynamicTypeSize(...DynamicTypeSize.xLarge)
            }
        }
        .toolbar {
            if !isTablet { title }
            if let webPath, place.hasPage(webPath) {
                TopButton {
                    Menu {
                        Button("Open in browser", systemImage: "safari") { place.openPage(webPath) }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
            }
        }
        .toolbarBackground(isOnlyPicture ? .hidden : .automatic, for: .navigationBar)
        .environment(\.colorScheme, isOnlyPicture ? .dark : scheme)
        .toolbarColorScheme(isOnlyPicture ? .dark : nil, for: .navigationBar)
        // Also in the background, where a live picture can be over other apps. The model ends it otherwise.
        .task { await screen.keepOpen() }
        .onAppear { screen.showDay() }
    }

    /// A phone on its side. The day is there again when it stands.
    private var isOnlyPicture: Bool { height == .compact && !textSize.isAccessibilitySize }

    private var onlyPicture: some View {
        GeometryReader { space in
            let height = space.size.height
            let size = CGSize(width: min(space.size.width, height * PictureShape.ratio), height: height)
            self.video(size).frame(maxWidth: .infinity)
                .overlay(alignment: .top) {
                    // The words and the buttons stay clear over any picture.
                    LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 96)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottomLeading) {
                    if screen.live?.state != .live || screen.part == .recordings {
                        line.frame(maxWidth: 520)
                            .padding(.bottom, 10)
                            .background(.black.opacity(0.7), in: .rect(cornerRadius: Radius.control))
                            .padding(.bottom, 12)
                    }
                }
        }
        .ignoresSafeArea(edges: screen.part == .recordings ? .top : .vertical)
    }

    @ViewBuilder private func page(in space: CGSize) -> some View {
        let width = space.width
        let scrolls = textSize.isAccessibilitySize
        // The day below it needs room too, which a tablet on its side does not have by itself.
        let most = space.height * (scrolls ? 1 : screen.part == .recordings ? 0.45 : 0.55)
        let picture = CGSize(width: width, height: min(width / PictureShape.ratio, most))
        // The picture stays while the day scrolls.
        if scrolls {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if isTablet { name }
                    self.picture(picture)
                    // Here a jump to an hour would take the picture away.
                    below { _ in }
                }
                // One part that is too wide would otherwise make all of them wider than the screen.
                .frame(width: width, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if isTablet { name }
                self.picture(picture)
                ScrollViewReader { scroll in
                    ScrollView {
                        below { hour in
                            withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo(hour, anchor: .center) }
                        }
                        .frame(width: width, alignment: .leading)
                    }
                }
            }
        }
    }

    /// A tablet has the tabs in the place of a title.
    private var name: some View {
        VStack(alignment: .leading, spacing: 2) {
            NameText(screen.title).narrow(.pageTitle).foregroundStyle(Palette.ink)
            if let detail = screen.row.detail {
                Text(detail).font(TypeScale.body).foregroundStyle(Palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, side)
        .padding(.bottom, 14)
    }

    private var title: some ToolbarContent {
        let name = VStack(alignment: .leading, spacing: 0) {
            NameText(screen.title).font(TypeScale.heading)
            if let detail = screen.row.detail {
                Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted).lineLimit(1)
            }
        }
        .foregroundStyle(Palette.ink)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        return LeadingTitle { name }
    }

    /// The picture, and the line that belongs to it.
    @ViewBuilder private func picture(_ size: CGSize) -> some View {
        video(size)
        line
    }

    @ViewBuilder private var line: some View {
        switch screen.part {
        case .live:
            if let live = screen.live {
                LiveLine(live: live, still: screen.still, state: screen.state(reading.context))
            }
        case .recordings:
            if let recordings = screen.recordings {
                RecordingLine(
                    recordings: recordings, finger: finger,
                    backToLive: screen.live == nil ? nil : { screen.show(.live) })
            }
        case nil: EmptyView()
        }
    }

    @ViewBuilder private func video(_ size: CGSize) -> some View {
        switch screen.part {
        case .live:
            if let live = screen.live {
                LivePicture(live: live, still: screen.still, name: screen.title, size: size)
                    // A finger on the timeline already looks at a recording.
                    .overlay {
                        if finger != nil, let picture = screen.recordings?.thumbnails.picture {
                            JPEGPicture(file: picture).background(Palette.subtle)
                        }
                    }
            }
        case .recordings:
            if let recordings = screen.recordings {
                RecordingPicture(
                    recordings: recordings, camera: screen.title, size: size, isScrubbing: finger != nil)
            }
        case nil:
            PicturePlace { StillPicture(still: screen.still) }.frame(width: size.width, height: size.height)
        }
    }

    @ViewBuilder private func below(_ showRow: @escaping (Date) -> Void) -> some View {
        if let recordings = screen.recordings {
            RecordingsDay(
                recordings: recordings, installation: place.name, isShown: screen.part == .recordings, finger: $finger,
                showRow: showRow
            ) { time in
                let wasLive = screen.part == .live
                if wasLive { screen.show(.recordings) }
                recordings.jump(to: time)
                // The picture goes on, as the live one did.
                if wasLive { recordings.play() }
            } open: { day in
                screen.show(.recordings)
                recordings.open(day)
            }
        }
    }
}

/// Stands beside the button that goes back, where the title of the system has little room.
private struct LeadingTitle<Content: View>: ToolbarContent {
    @ViewBuilder let content: () -> Content

    var body: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarLeading) { content().fixedSize() }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { content() }
        }
    }
}

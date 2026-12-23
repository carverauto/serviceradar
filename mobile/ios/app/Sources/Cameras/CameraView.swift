import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// The picture of a camera, live or recorded, with the little there is to do below it.
struct CameraView: View {
    let screen: CameraScreen
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            let picture = CGSize(width: width, height: min(width / PictureShape.ratio, space.size.height))
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.medium) {
                    part(picture)
                    about
                }
                .padding(.bottom, Spacing.medium)
                // One part that is too wide would otherwise make all of them wider than the screen.
                .frame(width: width, alignment: .leading)
            }
        }
        .background(Palette.canvas)
        // Also in the background, where a live picture can be over other apps. The model ends it otherwise.
        .task { await screen.keepOpen() }
    }

    @ViewBuilder private func part(_ picture: CGSize) -> some View {
        switch screen.part {
        case .live:
            if let live = screen.live {
                LivePicture(live: live, still: screen.still, name: screen.title, size: picture)
                PartChoice(screen: screen)
                LiveNotes(live: live, still: screen.still)
            }
        case .recordings:
            if let recordings = screen.recordings {
                RecordingsPart(
                    recordings: recordings, camera: screen.title, installation: place.name, picture: picture
                ) { PartChoice(screen: screen) }
            }
        case nil:
            PicturePlace { StillPicture(still: screen.still) }.frame(width: picture.width, height: picture.height)
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            RowItem(row: screen.row).accessibilityElement(children: .combine)
            PageRow(webPath: webPagePath("/cameras", screen.id), place: place)
        }
        .padding(.horizontal, side)
    }
}

/// Goes from the live picture to the recordings and back. Nothing when the user may see only one of them.
private struct PartChoice: View {
    let screen: CameraScreen
    @Environment(\.pageSide) private var side

    var body: some View {
        if screen.parts.count > 1, let part = screen.part {
            Picker("Picture", selection: Binding(get: { part }, set: { screen.show($0) })) {
                ForEach(screen.parts, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, side)
        }
    }
}

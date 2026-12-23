import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// How the network is: what broke, where, what broke first, and who has it.
struct HomeView: View {
    let board: StateBoard
    let place: Place
    @State private var fieldHeight: CGFloat = 0
    @State private var isFieldBehindBar = true
    @Environment(\.isTablet) private var isTablet
    private var reading = Reading()

    init(board: StateBoard, place: Place) {
        self.board = board
        self.place = place
    }

    var body: some View {
        ScrollView {
            // What it says counts from now.
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                HomeContent(board: board, place: place) { fieldHeight = $0 }
            }
        }
        .background(Palette.canvas)
        .fullWidth()
        .onScrollGeometryChange(for: Bool.self) { space in
            // The middle of the bar.
            space.contentOffset.y + space.contentInsets.top < fieldHeight + 22
        } action: {
            isFieldBehindBar = $1
        }
        .preference(key: HomeTone.Key.self, value: tone)
        .refreshable { await board.refresh(.home) }
        .whileVisible { await board.keepFresh(.home) }
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var tone: HomeTone {
        guard isFieldBehindBar, !isTablet else { return .canvas }
        return switch HomeField(board.state, name: place.name, reading.context).situation {
        case .critical: .critical
        case .calm: .calm
        case .acknowledged, .fault, .unknown, .old, .loading, .empty, .cameras: .canvas
        }
    }
}

private struct HomeContent: View {
    let board: StateBoard
    let place: Place
    let onHeight: (CGFloat) -> Void
    @Environment(\.isTablet) private var isTablet
    private var reading = Reading()

    init(board: StateBoard, place: Place, onHeight: @escaping (CGFloat) -> Void) {
        self.board = board
        self.place = place
        self.onHeight = onHeight
    }

    var body: some View {
        let (state, context) = (board.state, reading.context)
        let field = HomeField(state, name: place.name, context)
        VStack(alignment: .leading, spacing: 0) {
            if isTablet { TabletHeader(place: place) }
            if field.situation == .loading {
                HomeSkeleton()
            } else {
                HomeFieldView(field: field, board: board, place: place, context: context)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        onHeight($0)
                    }
                if field.situation == .old { OldOutage(field: field, state: state, context: context) }
                OtherOutages(state: state, context: context, place: place)
                if field.situation == .empty {
                    WaysToAddDevices()
                } else {
                    LastHoursView(state: state, context: context, isOld: field.situation == .old, place: place)
                }
                if [.calm, .fault, .unknown].contains(field.situation) {
                    DeviceTypesView(state: state, context: context)
                }
            }
        }
        .padding(.bottom, Spacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.isFieldBehindBar, !isTablet)
    }
}

/// The installation above Home, where the bar has only the tabs.
struct TabletHeader: View {
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        InstallationButton(name: place.name, open: place.openInstallations)
            .padding(.horizontal, side)
            .padding(.bottom, Spacing.medium)
    }
}

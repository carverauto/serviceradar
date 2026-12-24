import Accessibility
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// An alert: what happened, since when, what else changed at that time, and the answers to it.
struct AlertPageView: View {
    let screen: AlertScreen
    let place: Place
    @State private var fieldHeight: CGFloat = 0
    @State private var isFieldGone = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.pageSide) private var side
    @Environment(\.isTablet) private var isTablet
    private var reading = Reading()

    init(screen: AlertScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    /// Before its own answer what the lists know about it.
    private var alert: ServiceRadarExplore.Alert? {
        if let row = screen.alert.value { return ServiceRadarExplore.Alert(row) }
        return place.screens.board.state.open?.alerts.first { $0.id == screen.id }
    }

    var body: some View {
        let title = alert?.title ?? (screen.title.isEmpty ? "Alert" : screen.title)
        trial(title)
            .background(Palette.canvas)
            .unless("noInset") {
                $0.safeAreaInset(edge: .bottom, spacing: 0) {
                    if Trial.on("emptyInset") {
                        Color.gray.frame(height: 74)
                    } else if let alert, !textSize.isAccessibilitySize {
                        answers(to: alert)
                    }
                }
            }
            .unless("noFull") { $0.fullWidth() }
            .whileVisible { await screen.keepFresh() }
            .whileVisible { await screen.keepFactsFresh(place.access) }
            .onChange(of: result) {
                // Nothing else tells somebody who cannot see the screen. Nobody may hear it from a locked app,
                // which is in the background for its views.
                if scenePhase != .background, let result { AccessibilityNotification.Announcement(result).post() }
            }
            .navigationTitle(isFieldGone ? title : "")
            .toolbarTitleDisplayMode(Trial.on("pageLarge") ? .inlineLarge : .inline)
            .unless("noScheme") {
                $0.toolbarColorScheme(
                    ground == .critical && !isFieldGone && !isTablet ? .dark : nil, for: .navigationBar)
            }
            .only("inPage") { $0.toolbar(isTablet ? .automatic : .hidden, for: .tabBar) }
    }

    /// How the last answer ended.
    private var result: String? { screen.result?.message(installation: place.name, reading.context) }

    private func answers(to alert: ServiceRadarExplore.Alert) -> some View {
        // The top of the page says what has worked.
        AlertAnswers(screen: screen, alert: alert, result: screen.result?.isDone == true ? nil : result, place: place)
    }

    private var ground: FieldState {
        guard let alert, alert.isUnresolved else { return .plain }
        let isWaiting = alert.waits(at: Date())
        return switch alert.level {
        case .critical: isWaiting ? .critical : .criticalEdge
        case .warning: .warningEdge
        case .info: .plain
        }
    }

    @ViewBuilder private func trial(_ title: String) -> some View {
        if Trial.on("plain") {
            VStack { Text("History of this alert") }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if Trial.on("plainScroll") {
            ScrollView {
                Text("History of this alert")
                ForEach(0..<60, id: \.self) { Text("Line \($0)").frame(maxWidth: .infinity) }
            }
        } else {
            content(title)
        }
    }

    @ViewBuilder private func content(_ title: String) -> some View {
        if screen.alert.state == .failed(.notFound) {
            MessageView(title: title, message: APIError.notFound.message(for: place.name)) {}
        } else {
            ScrollView {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    VStack(alignment: .leading, spacing: 0) {
                        if let alert { page(of: alert) } else { waiting(title) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Spacing.large)
                    .environment(\.isFieldBehindBar, !isTablet)
                }
            }
            .unless("noField") {
                $0.onScrollGeometryChange(for: Bool.self) { space in
                    space.contentOffset.y + space.contentInsets.top > max(0, fieldHeight - 22)
                } action: {
                    Trial.log("field gone \($1)")
                    isFieldGone = $1
                }
            }
            .refreshable {
                await screen.alert.refresh()
                await screen.loadFacts(place.access)
            }
        }
    }

    @ViewBuilder private func waiting(_ title: String) -> some View {
        Verdict(title, detail: "", size: .page)
        PartRows(part: screen.alert, name: place.name) { _ in }.padding(.horizontal, side).padding(.top, 20)
    }

    @ViewBuilder private func page(of alert: ServiceRadarExplore.Alert) -> some View {
        let context = reading.context
        let page = AlertPage(alert, screen.facts, me: place.screens.board.state.access.email, context)
        StateField(ground) {
            AlertHeadline(page.title, detail: page.detail, sign: alert.sign(at: context.now)).padding(.top, -5)
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            fieldHeight = $0
        }
        // The largest text leaves no room for them below the page.
        if textSize.isAccessibilitySize || Trial.on("inline") { answers(to: alert) }
        AlertEvidence(screen: screen, alert: alert, page: page, context: context, place: place)
    }
}

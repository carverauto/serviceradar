import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// A device: whether it answers, and all that the server knows about it.
struct DevicePageView: View {
    let screen: DeviceScreen
    let place: Place
    @State private var headHeight: CGFloat = 0
    @State private var isHeadGone = false
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.isTablet) private var isTablet
    @Environment(\.verticalSizeClass) private var height
    private var reading = Reading()

    init(screen: DeviceScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let page = screen.page(reading.context)
        let title = page?.device.name ?? (screen.title.isEmpty ? "Device" : screen.title)
        // The answers stay in sight where the page has room beside them.
        let hasBar = !textSize.isAccessibilitySize && height != .compact
        content(title, answersInPage: !hasBar)
            .background(Palette.canvas)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let alert = page?.answered, hasBar {
                    answers(to: alert, page).accessibilityElement(children: .contain)
                        .accessibilityIdentifier("Answers")
                }
            }
            .fullWidth()
            .fadesAboveTabs(page?.answered == nil)
            .whileVisible { await screen.keepFresh(place.access) }
            .navigationTitle(isHeadGone ? title : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isHeadGone, let page {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: Spacing.small) {
                            StandingSign(standing: page.device.standing)
                            NameText(title).font(TypeScale.heading)
                        }
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .accessibilityElement(children: .combine)
                    }
                }
                if let page { TopButton { menu(page) } }
            }
    }

    private func answers(to alert: ServiceRadarExplore.Alert, _ page: DevicePage?) -> some View {
        AlertAnswers(alert: alert, device: page?.device.name, result: nil, isOnItsPage: false, place: place)
    }

    @ViewBuilder private func content(_ title: String, answersInPage: Bool) -> some View {
        if screen.identity.state == .failed(.notFound) {
            MessageView(title: title, message: APIError.notFound.message(for: place.name)) {}
        } else {
            ScrollView {
                // How long it is offline counts from now.
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    VStack(alignment: .leading, spacing: 0) {
                        let context = reading.context
                        if let page = screen.page(context) {
                            DeviceHead(page: page).onGeometryChange(for: CGFloat.self) {
                                $0.size.height
                            } action: {
                                headHeight = $0
                            }
                            if let alert = page.answered, answersInPage { answers(to: alert, page) }
                            DeviceParts(screen: screen, page: page, context: context, place: place)
                        } else {
                            waiting(title)
                        }
                        if screen.isLoading, screen.identity.value != nil {
                            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity)
                                .padding(.top, Spacing.large)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Spacing.xlarge)
                    .environment(\.isFieldBehindBar, !isTablet)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { space in
                space.contentOffset.y + space.contentInsets.top > max(0, headHeight - 40)
            } action: {
                isHeadGone = $1
            }
            .refreshable { await screen.refresh() }
        }
    }

    @ViewBuilder private func waiting(_ title: String) -> some View {
        Verdict(title, detail: "", size: .page)
        VStack(alignment: .leading, spacing: Spacing.small) {
            PartRows(part: screen.identity, name: place.name) { _ in }
        }
        .pageSidePadding()
        .padding(.top, 20)
    }

    private func menu(_ page: DevicePage) -> some View {
        Menu {
            if let webPath = page.device.webPath, place.hasPage(webPath) {
                Button("Open in browser", systemImage: "safari") { place.openPage(webPath) }
            }
            CopyFactsButton(fields: page.device.fields)
        } label: {
            Label("More", systemImage: "ellipsis")
        }
    }
}

/// The name, and whether it answers.
private struct DeviceHead: View {
    let page: DevicePage
    @Environment(\.pageSide) private var side

    var body: some View {
        let device = page.device
        StateField(ground) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Text(verbatim: device.name).narrow(.pageTitle).lineLimit(1).minimumScaleFactor(0.55)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StandingSign(standing: device.standing)
                    // The word stands out from the time and the place.
                    Text("\(Text(device.standing.rawValue).fontWeight(.semibold).foregroundStyle(color))\(Text(rest))")
                        .font(TypeScale.body)
                        .foregroundStyle(Palette.muted)
                }
                .accessibilityElement(children: .combine)
                if let note = page.note { Text(note).font(TypeScale.body).foregroundStyle(Palette.muted) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, side)
        }
    }

    /// " for 17 min, core switch at Porto"
    private var rest: String {
        let place = page.device.place.map { place in
            // An abbreviation, such as "UPS", stays as it is.
            place.dropFirst().first?.isUppercase == true ? place : place.prefix(1).lowercased() + place.dropFirst()
        }
        // A number stays with its unit.
        let length = page.device.length.map { " for \($0.replacing(" ", with: "\u{A0}"))" } ?? ""
        return length + (place.map { ", \($0)" } ?? "")
    }

    private var color: Color { page.device.standing == .offline ? Status.critical.foreground : Palette.ink }

    private var ground: FieldState {
        switch page.device.standing {
        case .offline: .criticalEdge
        case .unknown: .unknown
        case .online: .plain
        }
    }
}

extension View {
    /// The space at the sides of a page.
    func pageSidePadding() -> some View { modifier(PageSidePadding()) }
}

private struct PageSidePadding: ViewModifier {
    @Environment(\.pageSide) private var side

    func body(content: Content) -> some View { content.padding(.horizontal, side) }
}

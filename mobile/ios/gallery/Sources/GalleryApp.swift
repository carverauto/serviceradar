import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// Every shared part in every state, with invented data. The launch argument `-page` opens one page.
@main struct GalleryApp: App {
    @State private var page: GalleryPage

    init() {
        let name = UserDefaults.standard.string(forKey: "page") ?? ""
        _page = State(initialValue: GalleryPage(rawValue: name) ?? .home)
    }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                page.content
                Picker("Page", selection: $page) {
                    ForEach(GalleryPage.allCases, id: \.self) { Text($0.rawValue) }
                }
                .dynamicTypeSize(.large)
            }
            .background(Palette.canvas)
            .foregroundStyle(Palette.ink)
        }
    }
}

enum GalleryPage: String, CaseIterable {
    case home, taken, sites, calm, types, small, old, alert, limit, alerts, devices, bars, buttons, mark, right

    @MainActor @ViewBuilder var content: some View {
        switch self {
        case .home:
            ScrollView {
                HomePart(state: .critical)
                EventsPart()
            }
        case .taken: TakenPage()
        case .sites:
            ScrollView {
                SitesPart()
                EventsPart()
            }
        case .calm: ScrollView { CalmPart() }
        case .types: ScrollView { TypesPart() }
        case .small: ScrollView { SmallPart(state: .warningEdge) }
        case .old: ScrollView { SmallPart(state: .old) }
        case .alert: AlertPage()
        case .limit: ScrollView { LimitPart() }
        case .alerts: ScrollView { AlertsPart() }
        case .devices: ScrollView { DevicesPart() }
        case .bars: ScrollView { BarsPart() }
        case .buttons: ScrollView { ButtonsPart() }
        case .mark: MarkPart()
        case .right:
            ScrollView {
                HomePart(state: .critical)
                EventsPart()
            }.environment(\.layoutDirection, .rightToLeft)
        }
    }
}

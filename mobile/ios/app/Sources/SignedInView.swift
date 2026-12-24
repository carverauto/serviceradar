import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The tabs of one installation.
struct SignedInView: View {
    let model: AppModel
    let installation: Installation
    let bootstrap: Bootstrap
    let screens: Screens
    let openInstallations: () -> Void
    @State private var selection = AppTab.home
    @State private var homeTone = HomeTone.canvas
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.dynamicTypeSize) private var textSize

    private var isTablet: Bool { width == .regular && height == .regular }
    private var tabs: [AppTab] { AppTab.visible(for: bootstrap) }

    var body: some View {
        let badge = screens.board.state.badge(at: Date()).map { Text(verbatim: $0) }
        TabView(selection: $selection) {
            ForEach(tabs) { tab in
                Tab(value: tab) {
                    stack(of: tab)
                } label: {
                    Label(tab.title, systemImage: tab.symbol)
                        .environment(\.symbolVariants, tab == selection ? .fill : .none)
                }
                .badge(tab == .alerts && !Trial.on("noBadge") ? badge : nil)
            }
        }
        .environment(\.isTablet, isTablet)
        .onAppear { TrialWatch.shared.begin() }
        .unless("noRed") { $0.redBar(screens, on: selection) }
        .unless("noWrap") { $0.whileVisible { await screens.board.keepFresh(.badge) } }
        .onChange(of: tabs) {
            // The user may have lost the permission for the open tab.
            if !tabs.contains(selection) { selection = .home }
        }
        .unless("noWrap") {
            $0.sensoryFeedback(.success, trigger: screens.acknowledgements)
                .answers(screens, installation: installation.name)
        }
    }

    private func stack(of tab: AppTab) -> some View {
        let camera = cameraNextToList(in: tab)
        let path = Binding(
            get: { camera == nil ? screens.path(of: tab) : [] },
            set: { if camera == nil { screens.setPath($0, of: tab) } })
        // On a phone the answers to an alert have the place of the tab bar. Not set by the page: iOS 26 can leave the
        // bar there when the red bar goes at the same time.
        let isBarHidden =
            switch screens.path(of: tab).last {
            case .alert: !isTablet
            case .camera: Trial.on("fix") && height == .compact
            default: false
            }
        Trial.log("stack \(tab) hides=\(isBarHidden)")
        return NavigationStack(path: path) {
            root(of: tab, camera)
                .environment(\.isCovered, !screens.path(of: tab).isEmpty)
                .navigationDestination(for: Screen.self) { screen in
                    ScreenView(
                        screen: screen, tab: tab, screens: screens, installation: installation,
                        openInstallations: openInstallations, select: { selection = $0 })
                }
        }
        .unless("noStack") { $0.toolbar(isBarHidden ? .hidden : Trial.on("visible") ? .visible : .automatic, for: .tabBar) }
        .only("fix") { $0.hidesTabBar(isBarHidden) }
        .only("kit") { $0.background { TrialHider(isHidden: isBarHidden) } }
        .unless("noStrips") { $0.stateStrips(screens, on: tab) }
    }

    /// The camera that the user opened from the list, where there is room for both.
    private func cameraNextToList(in tab: AppTab) -> CameraScreen? {
        guard isTablet, !textSize.isAccessibilitySize,
            case .cameras? = screens.first(of: tab), case .camera(let camera)? = screens.path(of: tab).first
        else { return nil }
        return camera
    }

    @ViewBuilder private func root(of tab: AppTab, _ camera: CameraScreen?) -> some View {
        if case .unavailable(let reason) = access(to: tab) {
            MessageView(title: tab.title, message: reason) {}
        } else if let first = screens.first(of: tab) {
            let view = ScreenView(
                screen: first, tab: tab, screens: screens, installation: installation,
                openInstallations: openInstallations, select: { selection = $0 }, openedCamera: camera
            )
            // The first screen of Home can change while the app runs.
            .id(first)
            if tab == .home {
                view.toolbar { homeBar }
                    // The title is only for the button that comes back here.
                    .toolbar(removing: .title)
                    .onPreferenceChange(HomeTone.Key.self) { homeTone = $0 }
                    .unless("noScheme") { $0.toolbarColorScheme(homeTone == .canvas ? nil : .dark, for: .navigationBar) }
            } else {
                view
            }
        }
    }

    private func access(to tab: AppTab) -> Access {
        switch tab {
        // They say themselves what the user may not see.
        case .home, .explore: .available
        case .alerts: screens.access.access(to: .alerts)
        case .devices: bootstrap.access(to: .devices)
        case .cameras: bootstrap.access(to: .cameras)
        }
    }

    private var homeBar: some ToolbarContent {
        HomeBar(
            name: installation.name, account: bootstrap.account, tone: homeTone, isTablet: isTablet,
            openInstallations: openInstallations,
            addInstallation: { model.addInstallation() }, signOut: { model.signOut() })
    }
}

extension AppTab {
    fileprivate var symbol: String {
        switch self {
        case .home: "house"
        case .alerts: "bell"
        case .devices: "server.rack"
        case .cameras: "video"
        case .explore: "safari"
        }
    }
}

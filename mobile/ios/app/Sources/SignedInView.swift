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
    let openAbout: () -> Void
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
                .badge(tab == .alerts ? badge : nil)
            }
        }
        .environment(\.isTablet, isTablet)
        .redBar(screens, on: selection, isBelowTabs: !hasListBesideDetail(selection))
        .whileVisible { await screens.board.keepFresh(.badge) }
        .onChange(of: tabs) {
            // The user may have lost the permission for the open tab.
            if !tabs.contains(selection) { selection = .home }
        }
        .sensoryFeedback(.success, trigger: screens.acknowledgements)
        .answers(screens, installation: installation.name)
    }

    @ViewBuilder private func stack(of tab: AppTab) -> some View {
        if hasListBesideDetail(tab) {
            HStack(spacing: 0) {
                NavigationStack { root(of: tab, isBesideDetail: true) }
                    .stateStrips(screens, on: tab)
                    .environment(\.isBesideDetail, true)
                    .environment(\.pageSide, Spacing.side)
                    .frame(width: Self.listWidth)
                Palette.line.frame(width: 1).ignoresSafeArea().accessibilityHidden(true)
                detail(in: tab).pageSides()
            }
            .background(Palette.canvas)
        } else {
            let path = Binding(get: { screens.path(of: tab) }, set: { screens.setPath($0, of: tab) })
            NavigationStack(path: path) {
                root(of: tab).navigationDestination(for: Screen.self) { page($0, tab) }
            }
            .toolbar(isBarHidden(on: tab) ? .hidden : .automatic, for: .tabBar)
            .stateStrips(screens, on: tab)
        }
    }

    /// On a phone the answers to an alert have the place of the tab bar, and a camera needs the room. iOS 26.5 leaves the
    /// bar on the page of an alert, except with the largest text.
    private func isBarHidden(on tab: AppTab) -> Bool {
        guard !isTablet else { return false }
        return switch screens.path(of: tab).last {
        case .alert, .camera: true
        case .device(let device): device.hasAnswers
        default: false
        }
    }

    /// The width of a list beside what is open.
    private static let listWidth: CGFloat = 400

    /// On a tablet these lists have what a row opens beside them.
    private func hasListBesideDetail(_ tab: AppTab) -> Bool {
        guard isTablet, !textSize.isAccessibilitySize, case .available = access(to: tab) else { return false }
        // Nothing would stand beside an empty list.
        let isOpen = !screens.path(of: tab).isEmpty
        return switch screens.first(of: tab) {
        case .devices(let screen): isOpen || !screen.isEmpty
        case .cameras(let screen): tab != .home && (isOpen || !screen.isEmpty)
        case .alerts(let screen): isOpen || !screen.isEmpty
        default: false
        }
    }

    /// What is open beside the list, and what the user opened from there.
    @ViewBuilder private func detail(in tab: AppTab) -> some View {
        if let first = screens.path(of: tab).first {
            let rest = Binding(
                get: { Array(screens.path(of: tab).dropFirst()) }, set: { screens.setPath([first] + $0, of: tab) })
            NavigationStack(path: rest) {
                page(first, tab).navigationDestination(for: Screen.self) { page($0, tab) }
            }
            .id(first)
        } else {
            Palette.canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func page(_ screen: Screen, _ tab: AppTab, isBesideDetail: Bool = false) -> ScreenView {
        ScreenView(
            screen: screen, tab: tab, screens: screens, installation: installation,
            openInstallations: openInstallations, select: { selection = $0 }, isBesideDetail: isBesideDetail)
    }

    @ViewBuilder private func root(of tab: AppTab, isBesideDetail: Bool = false) -> some View {
        if case .unavailable(let reason) = access(to: tab) {
            MessageView(title: tab.title, message: reason) {}
        } else if let first = screens.first(of: tab) {
            // The first screen of Home can change while the app runs.
            let view = page(first, tab, isBesideDetail: isBesideDetail).id(first)
            if tab == .home {
                view.toolbar { homeBar }
                    // The title is only for the button that comes back here.
                    .toolbar(removing: .title)
                    .onPreferenceChange(HomeTone.Key.self) { homeTone = $0 }
                    .toolbarColorScheme(homeTone == .canvas ? nil : .dark, for: .navigationBar)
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
            hasLargestText: textSize.isAccessibilitySize, openInstallations: openInstallations,
            addInstallation: { model.addInstallation() }, openAbout: openAbout, signOut: { model.signOut() })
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

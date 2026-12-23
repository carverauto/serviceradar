import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import SwiftUI

/// The tabs of one installation.
struct SignedInView: View {
    let model: AppModel
    let installation: Installation
    let bootstrap: Bootstrap
    let screens: Screens
    let open: (Feature) -> Void
    @State private var selection = AppTab.home
    private var reading = Reading()
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.dynamicTypeSize) private var textSize

    init(
        model: AppModel, installation: Installation, bootstrap: Bootstrap, screens: Screens,
        open: @escaping (Feature) -> Void
    ) {
        self.model = model
        self.installation = installation
        self.bootstrap = bootstrap
        self.screens = screens
        self.open = open
    }

    private var tabs: [AppTab] { AppTab.visible(for: bootstrap) }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(tabs) { tab in
                Tab(tab.title, systemImage: tab.symbol, value: tab) { stack(of: tab) }
            }
        }
        .onChange(of: tabs) {
            // The user may have lost the permission for the open tab.
            if !tabs.contains(selection) { selection = .home }
        }
        .alert(
            "Favorite not saved", isPresented: .constant(screens.favoriteNotSaved != nil),
            presenting: screens.favoriteNotSaved
        ) { _ in
            Button("OK") { screens.dismissFavoriteNotSaved() }
        } message: { error in
            Text(error.message(for: installation.name))
        }
        // The user has left the alert before the answer came.
        .alert(
            Text(verbatim: screens.alertResult?.title ?? ""), isPresented: .constant(screens.alertResult != nil),
            presenting: screens.alertResult
        ) { _ in
            Button("OK") { screens.dismissAlertResult() }
        } message: { result in
            Text(result.message(installation: installation.name, reading.context))
        }
    }

    private func stack(of tab: AppTab) -> some View {
        let camera = cameraNextToList(in: tab)
        let path = Binding(
            get: { camera == nil ? screens.path(of: tab) : [] },
            set: { if camera == nil { screens.setPath($0, of: tab) } })
        return NavigationStack(path: path) {
            root(of: tab, camera)
                .toolbar {
                    if tab == .home, screens.access.canSee(.alerts) {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Alerts", systemImage: "bell") { screens.openList(.alerts, in: tab) }
                        }
                    }
                    // On an iPad the tabs are in this bar, and leave no room for a third button after them.
                    ToolbarItem(placement: width == .regular ? .topBarLeading : .topBarTrailing) { accountMenu }
                }
                .navigationDestination(for: Screen.self) { screen in
                    ScreenView(screen: screen, tab: tab, screens: screens, installation: installation)
                }
        }
    }

    /// The camera that the user opened from the list, where there is room for both.
    private func cameraNextToList(in tab: AppTab) -> CameraScreen? {
        guard width == .regular, height == .regular, !textSize.isAccessibilitySize,
            case .cameras? = screens.first(of: tab), case .camera(let camera)? = screens.path(of: tab).first
        else { return nil }
        return camera
    }

    @ViewBuilder private func root(of tab: AppTab, _ camera: CameraScreen?) -> some View {
        if tab.feature != nil, access(to: tab) == .available, let first = screens.first(of: tab) {
            ScreenView(screen: first, tab: tab, screens: screens, installation: installation, openedCamera: camera)
                // The user's home can change while the app runs.
                .id(first)
        } else {
            AreaPlaceholder(symbol: tab.symbol, title: tab.title, access: access(to: tab))
                .navigationTitle(tab.title)
        }
    }

    private func access(to tab: AppTab) -> Access {
        switch tab {
        // They say themselves what the user may not see.
        case .home, .observe: .available
        case .dashboards: bootstrap.access(to: .dashboards)
        case .devices: bootstrap.access(to: .devices)
        case .cameras: bootstrap.access(to: .cameras)
        }
    }

    private var accountMenu: some View {
        let account = bootstrap.account
        return Menu {
            Section {
                Text(account.name)
                if let email = account.email, email != account.name { Text(email) }
                Text(installation.name)
            }
            Button("Switch installation", systemImage: "arrow.left.arrow.right") { open(.manageInstallations) }
            Button("Add installation", systemImage: "plus") { model.addInstallation() }
            Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                model.signOut()
            }
        } label: {
            Label("Account", systemImage: "person.crop.circle")
        }
    }
}

extension AppTab {
    fileprivate var symbol: String {
        switch self {
        case .home: "house"
        case .dashboards: "square.grid.2x2"
        case .devices: "server.rack"
        case .observe: "waveform.path.ecg"
        case .cameras: "video"
        }
    }
}

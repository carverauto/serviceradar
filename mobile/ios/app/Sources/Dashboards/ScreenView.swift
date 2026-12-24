import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// Shows one screen of a tab, and does what a tap on it asks for.
struct ScreenView: View {
    let screen: Screen
    let tab: AppTab
    let screens: Screens
    let installation: Installation
    let openInstallations: () -> Void
    let select: (AppTab) -> Void
    /// The camera that is open next to the list of cameras.
    var openedCamera: CameraScreen?
    @Environment(\.openURL) private var openURL
    @Environment(\.isTablet) private var isTablet
    @Environment(\.verticalSizeClass) private var height
    @State private var isPageMissing = false

    var body: some View {
        page
            .alert("Page not opened", isPresented: $isPageMissing) {
                Button("OK") {}
            } message: {
                Text("The page could not be opened. Try again.")
            }
    }

    @ViewBuilder private var page: some View {
        switch screen {
        // Their own bars and pictures go down to the edge.
        case .alert, .camera, .editor: content
        default: content.fadesAboveTabs()
        }
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .state(let board): HomeView(board: board, place: place)
        case .alerts(let alerts): AlertsView(screen: alerts, place: place)
        case .explore(let folder): ExploreView(folder: folder, place: place, actions: actions)
        case .folder(let folder):
            FolderView(folder: folder, name: installation.name, actions: actions) {
                screens.openSearch(in: tab)
            }
        case .search(let search):
            SearchView(search: search, name: installation.name, actions: actions)
        case .dashboard(let dashboard):
            DashboardView(
                screen: dashboard, name: installation.name,
                setFavorite: { screens.setFavorite($0, dashboard.type, id: dashboard.id) },
                openPage: { openPage($0) },
                links: MapLinks(
                    canOpen: { screens.access.canOpen($0) },
                    open: { link, title in screens.open(link, title: title, in: tab) }))
        case .list, .device, .interfaces, .interface, .trace, .record, .alert, .editor, .result, .savedQueries:
            ExploreScreenView(screen: screen, place: place)
        case .cameras(let list): CamerasView(screen: list, opened: openedCamera, place: place)
        case .camera(let camera):
            CameraView(screen: camera, place: place)
                // It stays inside of the safe area, so its words need no more room beside the camera of the phone.
                .environment(\.pageSide, isTablet ? Spacing.wideSide : Spacing.side)
                .navigationTitle(camera.title)
                .navigationBarTitleDisplayMode(.inline)
                // On its side, a phone has room only for the picture.
                .unless("fix") { $0.toolbar(height == .compact ? .hidden : .automatic, for: .tabBar) }
        }
    }

    private var place: Place {
        Place(
            tab: tab, screens: screens, installation: installation, openPage: { openPage($0) },
            openInstallations: openInstallations, select: select)
    }

    private var actions: CatalogActions {
        CatalogActions(
            openFolder: { id, title in screens.openFolder(id, title: title, in: tab) },
            openDashboard: { entry in
                if entry.opensInApp { screens.open(entry, in: tab) } else { openPage(entry.webPath) }
            },
            setFavorite: { entry, isFavorite in screens.setFavorite(isFavorite, entry.type, id: entry.id) })
    }

    private func openPage(_ webPath: String) {
        guard let page = installation.address.pageURL(webPath) else {
            isPageMissing = true
            return
        }
        openURL(page) { isOpen in isPageMissing = !isOpen }
    }
}

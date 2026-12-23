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
    @Environment(\.horizontalSizeClass) private var width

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
            "Favorite not saved",
            isPresented: Binding(
                get: { screens.favoriteNotSaved != nil },
                set: { if !$0 { screens.dismissFavoriteNotSaved() } }),
            presenting: screens.favoriteNotSaved
        ) { _ in
            Button("OK") {}
        } message: { error in
            Text(error.message(for: installation.name))
        }
    }

    private func stack(of tab: AppTab) -> some View {
        let path = Binding(get: { screens.path(of: tab) }, set: { screens.setPath($0, of: tab) })
        return NavigationStack(path: path) {
            root(of: tab)
                .toolbar {
                    // On an iPad the tabs are in this bar, and leave no room for a third button after them.
                    ToolbarItem(placement: width == .regular ? .topBarLeading : .topBarTrailing) { accountMenu }
                }
                .navigationDestination(for: Screen.self) { screen in
                    ScreenView(screen: screen, tab: tab, screens: screens, installation: installation)
                }
        }
    }

    @ViewBuilder private func root(of tab: AppTab) -> some View {
        if access(to: tab) == .available, let first = screens.first(of: tab) {
            ScreenView(screen: first, tab: tab, screens: screens, installation: installation)
                // The user's home can change while the app runs.
                .id(first)
        } else {
            AreaPlaceholder(symbol: tab.symbol, title: tab.title, access: access(to: tab))
                .navigationTitle(tab.title)
        }
    }

    private func access(to tab: AppTab) -> Access {
        switch tab {
        case .home: .available
        case .dashboards: bootstrap.access(to: .dashboards)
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
        }
    }
}

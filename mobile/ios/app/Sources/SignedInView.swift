import ServiceRadarAppModel
import ServiceRadarCore
import SwiftUI

/// The tabs of one installation.
struct SignedInView: View {
    let model: AppModel
    let installation: Installation
    let bootstrap: Bootstrap
    let showInstallations: () -> Void
    @State private var selection = AppTab.home

    private var tabs: [AppTab] { AppTab.visible(for: bootstrap) }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(tabs) { tab in
                Tab(tab.title, systemImage: tab.symbol, value: tab) {
                    NavigationStack {
                        content(of: tab)
                            .navigationTitle(tab.title)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) { accountMenu }
                            }
                    }
                }
            }
        }
        .onChange(of: tabs) {
            // The user may have lost the permission for the open tab.
            if !tabs.contains(selection) { selection = .home }
        }
    }

    @ViewBuilder private func content(of tab: AppTab) -> some View {
        switch tab {
        case .home: HomeTab()
        case .dashboards: DashboardsTab(access: bootstrap.access(to: .dashboards))
        case .devices: DevicesTab(access: bootstrap.access(to: .devices))
        case .observe:
            ObserveTab(observability: bootstrap.access(to: .observability), flows: bootstrap.access(to: .flows))
        case .cameras: CamerasTab(access: bootstrap.access(to: .cameras))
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
            Button("Switch installation", systemImage: "arrow.left.arrow.right") { showInstallations() }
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

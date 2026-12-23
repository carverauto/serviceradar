import ServiceRadarAppModel
import ServiceRadarDesign
import SwiftUI

/// Shows the screen for the state the app is in.
struct RootView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    /// What is open over the screen.
    @State private var opened: Feature?

    private var isShowingInstallations: Binding<Bool> {
        Binding(get: { opened == .manageInstallations }, set: { if !$0 { opened = nil } })
    }

    var body: some View {
        ZStack {
            Palette.canvas.ignoresSafeArea()
            screen
        }
        .pageSides()
        .sheet(isPresented: isShowingInstallations) { InstallationsView(model: model).pageSides() }
        // The sheet shows it itself, because nothing can appear over it from here.
        .notRemovedAlert(for: opened == .manageInstallations ? nil : model.notRemoved, in: model)
        .tint(Palette.brand)
        .foregroundStyle(Palette.ink)
        .onAppear { model.start() }
        .onChange(of: model.list.installations.isEmpty) {
            // The list closes with its last entry.
            if model.list.installations.isEmpty { opened = nil }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { model.refresh() }
        }
    }

    /// The same line as above Home.
    @ToolbarContentBuilder private var installation: some ToolbarContent {
        if let name = model.state.installation?.name {
            let button = InstallationButton(name: name) { opened = .manageInstallations }.padding(.leading, 4)
            if #available(iOS 26, *) {
                ToolbarItem(placement: .topBarLeading) { button }.sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) { button }
            }
        }
    }

    @ViewBuilder private var screen: some View {
        switch model.state {
        case .starting:
            ProgressView()
        case .connect, .checking, .failed(_, during: .check):
            ConnectView(model: model)
        case .ready(let installation, let bootstrap):
            if let screens = model.screens {
                SignedInView(
                    model: model, installation: installation, bootstrap: bootstrap, screens: screens,
                    openInstallations: { opened = .manageInstallations }
                )
                // Nothing of one installation's screens may stay when the user opens another.
                .id(installation.id)
            }
        case .signIn, .signingIn, .loading, .signingOut, .failed:
            NavigationStack {
                StatusView(model: model).toolbar { installation }.navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

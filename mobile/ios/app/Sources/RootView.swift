import ServiceRadarAppModel
import SwiftUI

/// Shows the screen for the state the app is in.
struct RootView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingInstallations = false

    var body: some View {
        ZStack { screen }
            .sheet(isPresented: $isShowingInstallations) { InstallationsView(model: model) }
            // The sheet shows it itself, because nothing can appear over it from here.
            .notRemovedAlert(for: isShowingInstallations ? nil : model.notRemoved, in: model)
            .onAppear { model.start() }
            .onChange(of: scenePhase) {
                if scenePhase == .active { model.refresh() }
            }
    }

    @ViewBuilder private var screen: some View {
        switch model.state {
        case .starting:
            ProgressView()
        case .connect, .checking, .failed(_, during: .check):
            ConnectView(model: model)
        case .ready(let installation, let bootstrap):
            SignedInView(
                model: model, installation: installation, bootstrap: bootstrap,
                showInstallations: { isShowingInstallations = true }
            )
            // Nothing of one installation's screens may stay when the user opens another.
            .id(installation.id)
        case .signIn, .signingIn, .loading, .signingOut, .failed:
            NavigationStack {
                StatusView(model: model)
                    .toolbar {
                        if model.state.installation != nil {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Installations", systemImage: "building.2") { isShowingInstallations = true }
                            }
                        }
                    }
            }
        }
    }
}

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

    private var isProvisional: Bool {
        guard let shown = model.state.installation else { return false }
        return !model.list.installations.contains { $0.id == shown.id }
    }

    var body: some View {
        ZStack {
            Palette.canvas.ignoresSafeArea()
            screen
        }
        .sheet(isPresented: isShowingInstallations) { InstallationsView(model: model) }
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
                    open: { opened = $0 }
                )
                // Nothing of one installation's screens may stay when the user opens another.
                .id(installation.id)
            }
        case .signIn, .signingIn, .loading, .signingOut, .failed:
            NavigationStack {
                StatusView(model: model)
                    .toolbar {
                        if isProvisional {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Change address") { model.cancelAdding() }
                            }
                        }
                        if model.state.installation != nil, !model.list.installations.isEmpty {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Installations", systemImage: "building.2") { opened = .manageInstallations }
                            }
                        }
                    }
            }
        }
    }
}

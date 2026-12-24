import ServiceRadarAppModel
import ServiceRadarDesign
import SwiftUI

/// Sign-in, waiting and failures of one installation.
struct StatusView: View {
    let model: AppModel
    @State private var isConfirmingStartOver = false

    var body: some View {
        switch model.state {
        case .signIn(let installation, let notice):
            signIn(to: installation, notice: notice, isBusy: false)
        case .signingIn(let installation):
            signIn(to: installation, notice: nil, isBusy: true)
        case .loading(let installation):
            ProgressView("Connecting to \(installation.name)")
        case .signingOut(let installation):
            ProgressView("Signing out of \(installation.name)")
        case .failed(let failure, let step):
            failed(failure, at: step.name)
        case .starting, .connect, .checking, .ready:
            EmptyView()
        }
    }

    private func signIn(to installation: Installation, notice: SignInNotice?, isBusy: Bool) -> some View {
        MessageView(
            symbol: "person.badge.key", title: "Sign in to \(installation.name)",
            message: notice?.message ?? "The browser opens the sign-in page of this installation."
        ) {
            Button("Sign in") { model.signIn() }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Palette.onBrand)
                .disabled(isBusy)
            if isBusy { ProgressView() }
        }
    }

    private func failed(_ failure: AppFailure, at name: String) -> some View {
        MessageView(
            symbol: "exclamationmark.triangle", title: failure.title, message: failure.message(for: name)
        ) {
            Button("Try again") { model.retry() }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Palette.onBrand)
            if failure == .savedListUnreadable {
                Button("Start over", role: .destructive) { isConfirmingStartOver = true }
                    .confirmationDialog(
                        "Remove all installations from this device?", isPresented: $isConfirmingStartOver,
                        titleVisibility: .visible
                    ) {
                        Button("Remove all", role: .destructive) { model.startOver() }
                    } message: {
                        Text("You are signed out of all of them, and their data is deleted from this device.")
                    }
            }
        }
    }
}

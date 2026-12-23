import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarUI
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
            Waiting(text: "Connecting to \(installation.name)")
        case .signingOut(let installation):
            Waiting(text: "Signing out of \(installation.name)")
        case .failed(let failure, let step):
            failed(failure, at: step.name)
        case .starting, .connect, .checking, .ready:
            EmptyView()
        }
    }

    private func signIn(to installation: Installation, notice: SignInNotice?, isBusy: Bool) -> some View {
        MessageView(
            title: "Sign in to \(installation.name)",
            message: notice?.message ?? "The browser opens the sign-in page of this installation."
        ) {
            Button("Sign in") { model.signIn() }
                .buttonStyle(PillStyle(.main, fills: true, isBusy: isBusy))
                .disabled(isBusy)
        }
    }

    private func failed(_ failure: AppFailure, at name: String) -> some View {
        MessageView(title: failure.title, message: failure.message(for: name), isUnknown: true) {
            Button("Try again") { model.retry() }.buttonStyle(PillStyle(.main, fills: true))
            if failure == .savedListUnreadable {
                Button("Start over", role: .destructive) { isConfirmingStartOver = true }
                    .buttonStyle(PillStyle(.second, fills: true))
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

private struct Waiting: View {
    let text: String
    @Environment(\.pageSide) private var side

    var body: some View {
        VStack(spacing: Spacing.large) {
            BrandMark(.tile, size: 72)
            HStack(spacing: 12) {
                ProgressView()
                Text(text).font(TypeScale.body).foregroundStyle(Palette.muted)
            }
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, side)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }
}

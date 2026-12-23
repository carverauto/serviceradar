import ServiceRadarAppModel
import ServiceRadarCore
import SwiftUI

/// The installation the user is signed in to. The app has nothing to show of it yet, and says so.
struct SignedInView: View {
    let model: AppModel
    let installation: Installation
    let bootstrap: Bootstrap
    let open: (Feature) -> Void

    var body: some View {
        NavigationStack {
            MessageView(
                symbol: "hammer", title: "ServiceRadar",
                message: "This part of the app is not ready yet. Use ServiceRadar in the browser."
            ) {}
            .toolbar { ToolbarItem(placement: .topBarTrailing) { accountMenu } }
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

import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// What lies behind the bar of Home.
enum HomeTone: Equatable, Sendable {
    case canvas, critical, calm

    var tone: Tone {
        switch self {
        case .canvas: .canvas
        case .critical: .critical
        case .calm: .calm
        }
    }

    struct Key: PreferenceKey {
        static let defaultValue = HomeTone.canvas
        static func reduce(value: inout HomeTone, nextValue: () -> HomeTone) {
            if value == .canvas { value = nextValue() }
        }
    }
}

/// The mark, the installation and the account, above everything on Home.
struct HomeBar: ToolbarContent {
    let name: String
    let account: Account
    let tone: HomeTone
    /// A tablet has the tabs in the middle of the bar, and the installation stands on the page.
    let isTablet: Bool
    /// The bar tells its own views a smaller text size than the page has.
    let hasLargestText: Bool
    let openInstallations: () -> Void
    let addInstallation: () -> Void
    let openAbout: () -> Void
    let signOut: () -> Void

    var body: some ToolbarContent {
        if !isTablet {
            if #available(iOS 26, *) {
                ToolbarItem(placement: .topBarLeading) { installation }.sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) { installation }
            }
        }
        TopButton(tone: tone.tone) {
            AccountMenu(
                account: account, installation: name, hasLargestText: hasLargestText,
                openInstallations: openInstallations, addInstallation: addInstallation, openAbout: openAbout,
                signOut: signOut)
        }
    }

    private var installation: some View {
        // In line with the page below.
        InstallationButton(name: name, tone: tone, open: openInstallations).padding(.leading, 4)
    }
}

/// Who is signed in, and what they can do with the installation.
private struct AccountMenu: View {
    let account: Account
    let installation: String
    let hasLargestText: Bool
    let openInstallations: () -> Void
    let addInstallation: () -> Void
    let openAbout: () -> Void
    let signOut: () -> Void

    var body: some View {
        Menu {
            // The names alone would fill the screen, and nothing would show that there is more below.
            if hasLargestText {
                actions
                user
            } else {
                user
                actions
            }
        } label: {
            Label("Account", systemImage: "person")
        }
    }

    private var user: some View {
        Section {
            Text(account.name)
            if let email = account.email, email != account.name { Text(email) }
            Text(installation)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Switch installation", systemImage: "arrow.left.arrow.right", action: openInstallations)
        Button("Add installation", systemImage: "plus", action: addInstallation)
        Button("About ServiceRadar", systemImage: "info.circle", action: openAbout)
        Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive, action: signOut)
    }
}

/// The mark and the name of the installation. It leads to the others.
struct InstallationButton: View {
    let name: String
    var tone = HomeTone.canvas
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                BrandMark(tone == .canvas ? .tile : .field, size: 32)
                Text(name).font(TypeScale.heading).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(tone.tone.ink)
            // The bar has one height in all text sizes.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .frame(maxWidth: 270, minHeight: 44, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityHint("Installations")
        .accessibilityIdentifier("Installations")
    }
}

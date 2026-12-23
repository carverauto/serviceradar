import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// A page that is only a message, with what the user can do about it. It scrolls when large text does not fit.
struct MessageView<Actions: View>: View {
    let title: String
    let message: String
    /// Nothing is known now, as on Home without a connection.
    var isUnknown = false
    @ViewBuilder let actions: () -> Actions
    @Environment(\.pageSide) private var side

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).narrow(.pageTitle).accessibilityAddTraits(.isHeader)
                if !message.isEmpty { Text(message).font(TypeScale.body).foregroundStyle(Palette.muted) }
                VStack(spacing: Spacing.betweenButtons) { actions() }.padding(.top, Spacing.small)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 480, alignment: .leading)
            .padding(.horizontal, side)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(OldGround(isOn: isUnknown))
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Palette.canvas)
        .fullWidth()
    }
}

private struct OldGround: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        if isOn { StateField(.old) { content } } else { content }
    }
}

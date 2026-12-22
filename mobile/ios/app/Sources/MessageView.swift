import ServiceRadarDesign
import SwiftUI

/// A message in the middle of the screen with what the user can do about it.
/// It scrolls when large text does not fit.
struct MessageView<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        GeometryReader { screen in
            ScrollView {
                VStack(spacing: Spacing.medium) {
                    Image(systemName: symbol)
                        .font(TypeScale.metric)
                        .foregroundStyle(Palette.muted)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(TypeScale.title)
                        .accessibilityAddTraits(.isHeader)
                    Text(message)
                        .font(TypeScale.body)
                        .foregroundStyle(Palette.muted)
                    actions()
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .padding(Spacing.medium)
                .frame(maxWidth: .infinity, minHeight: screen.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Palette.canvas)
    }
}

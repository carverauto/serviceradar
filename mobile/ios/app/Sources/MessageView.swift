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
                VStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(message)
                        .foregroundStyle(.secondary)
                    actions()
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .padding()
                .frame(maxWidth: .infinity, minHeight: screen.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

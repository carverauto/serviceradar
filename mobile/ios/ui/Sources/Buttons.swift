import ServiceRadarDesign
import SwiftUI

/// A pill. `answer` is for Acknowledge and is never green: green is for Connect, Run and Try again.
public struct PillStyle: ButtonStyle {
    public enum Kind: Sendable {
        case main, answer, second
    }

    /// Wider ones are no longer read as a button.
    private static let mostWidth: CGFloat = 420

    let kind: Kind
    let fills: Bool
    let isBusy: Bool
    @Environment(\.tone) private var tone
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .body) private var height = 54

    /// `fills` takes the room that is left in the row. A busy button has a ring and cannot be pressed.
    public init(_ kind: Kind, fills: Bool = false, isBusy: Bool = false) {
        self.kind = kind
        self.fills = fills
        self.isBusy = isBusy
    }

    public func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Spacing.small) {
            if isBusy { ProgressView().tint(foreground) }
            configuration.label
        }
        .font(TypeScale.button)
        .multilineTextAlignment(.center)
        .foregroundStyle(foreground)
        .padding(.horizontal, fills ? 12 : 22)
        .padding(.vertical, Spacing.small)
        .frame(maxWidth: fills || textSize.isAccessibilitySize ? Self.mostWidth : nil, minHeight: height)
        .background(background, in: .capsule)
        .contentShape(.capsule)
        .modifier(Pressed(isPressed: configuration.isPressed))
        .opacity(isEnabled || isBusy ? 1 : 0.4)
        .allowsHitTesting(!isBusy)
    }

    private var background: Color {
        switch kind {
        case .main: tone.main
        case .answer: tone.answer
        case .second: tone.selected
        }
    }

    private var foreground: Color {
        switch kind {
        case .main: tone.onMain
        case .answer: tone.onAnswer
        case .second: tone.ink
        }
    }
}

/// A round button with a symbol. Its label is the text that VoiceOver reads.
public struct RoundStyle: ButtonStyle {
    let size: CGFloat
    @Environment(\.tone) private var tone
    @Environment(\.isEnabled) private var isEnabled

    public init(size: CGFloat = 44) { self.size = size }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: size * 0.4, weight: .medium))
            .foregroundStyle(tone.ink)
            .frame(width: size, height: size)
            .background(tone.selected, in: .circle)
            .contentShape(.circle)
            .modifier(Pressed(isPressed: configuration.isPressed))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct Pressed: ViewModifier {
    let isPressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(isPressed ? 0.85 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.28), value: isPressed)
    }
}

/// Buttons beside each other, and below each other in the largest text sizes.
public struct ButtonRow<Content: View>: View {
    let content: Content
    @Environment(\.dynamicTypeSize) private var textSize

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: Spacing.betweenButtons))
            : AnyLayout(HStackLayout(spacing: Spacing.betweenButtons))
        layout { content }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

import ServiceRadarDesign
import SwiftUI

/// The ground of the first part of a page. It says how the network is before a word is read.
public enum FieldState: Equatable, Sendable {
    /// Critical, and nobody has it.
    case critical
    /// Everything answers.
    case calm
    /// Critical, and somebody has it.
    case criticalEdge
    /// Something small, or only a warning.
    case warningEdge
    /// Nothing is known to be wrong, but not all is known.
    case unknown
    /// The last known state, because there is no newer one.
    case old
    case plain

    var tone: Tone {
        switch self {
        case .critical: .critical
        case .calm: .calm
        case .criticalEdge, .warningEdge, .unknown, .old, .plain: .canvas
        }
    }
}

/// The first part of a page, from the top of the screen. Its content keeps the space at the sides itself, because
/// drawings run to the edge.
public struct StateField<Content: View>: View {
    let state: FieldState
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isFieldBehindBar) private var isBehindBar

    public init(_ state: FieldState, @ViewBuilder content: () -> Content) {
        self.state = state
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Without the bar on it, its color begins right above the words.
            .padding(.top, isBehindBar ? 0 : Spacing.medium)
            .padding(.bottom, state == .old ? 34 : Spacing.aboveSection)
            .environment(\.tone, state.tone)
            .foregroundStyle(state.tone.ink)
            .background { ground }
            .overlay(alignment: .leading) { edge }
            .overlay(alignment: .bottom) { if state == .old { Hatch().frame(height: 12) } }
    }

    /// The red runs out upwards when somebody takes the alert.
    private var ground: some View {
        ZStack(alignment: .top) {
            base.modifier(AboveScreen(color: base))
            Palette.Field.critical
                .scaleEffect(y: state == .critical ? 1 : 0, anchor: .top)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.42), value: state)
            // The part above goes last.
            Color.clear.modifier(AboveScreen(color: Palette.Field.critical))
                .opacity(state == .critical ? 1 : 0)
                .animation(reduceMotion ? nil : .linear(duration: 0.1).delay(0.32), value: state)
        }
    }

    private var base: Color {
        switch state {
        case .calm: Palette.Field.calm
        case .old: Palette.surface
        case .critical, .criticalEdge, .warningEdge, .unknown, .plain: Palette.canvas
        }
    }

    @ViewBuilder private var edge: some View {
        switch state {
        case .criticalEdge: Status.critical.fill.frame(width: 6).modifier(AboveScreen(color: Status.critical.fill))
        case .warningEdge: Status.warning.fill.frame(width: 6).modifier(AboveScreen(color: Status.warning.fill))
        case .unknown: Hatch().frame(width: 6)
        case .critical, .calm, .old, .plain: EmptyView()
        }
    }
}

/// Goes on above, for the status bar and for a page that is pulled down.
private struct AboveScreen: ViewModifier {
    let color: Color
    @Environment(\.isFieldBehindBar) private var isOn

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) { if isOn { color.frame(height: 1000).offset(y: -1000) } }
    }
}

/// Diagonal lines: this is not known.
struct Hatch: View {
    @Environment(\.tone) private var tone

    var body: some View {
        Canvas { context, size in
            var lines = Path()
            for x in stride(from: -size.height, to: size.width + size.height, by: 7) {
                lines.move(to: CGPoint(x: x, y: size.height))
                lines.addLine(to: CGPoint(x: x + size.height, y: 0))
            }
            context.stroke(lines, with: .color(tone.outline), lineWidth: 1.8)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

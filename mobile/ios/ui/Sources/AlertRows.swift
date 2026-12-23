import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// A line of the list of alerts. At its end stand a small drawing, if there is one, and the age.
public struct AlertRow<Small: View>: View {
    let sign: AlertSign
    let title: String
    let detail: String
    let age: String
    let small: Small
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    public init(
        _ sign: AlertSign, title: String, detail: String, age: String, @ViewBuilder small: () -> Small = { EmptyView() }
    ) {
        self.sign = sign
        self.title = title
        self.detail = detail
        self.age = age
        self.small = small()
    }

    public var body: some View {
        let isLarge = textSize.isAccessibilitySize
        let layout =
            isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xsmall))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            SignMark(sign, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(TypeScale.heading).foregroundStyle(Palette.ink)
                if !detail.isEmpty { Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: Spacing.xsmall) {
                if !isLarge { small }
                Text(age).font(TypeScale.caption).foregroundStyle(Palette.muted)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 10)
        .padding(.horizontal, side)
        .frame(minHeight: 68)
        .overlay(alignment: .bottom) {
            Palette.line.frame(height: 0.5).padding(.leading, side + (isLarge ? 0 : 34)).padding(.trailing, side)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// The critical alert that nobody has, at the top of the list of alerts. `drawing` takes the width up to the edge.
public struct AlertBand<Content: View, Actions: View>: View {
    let title: String
    let detail: String
    let drawing: Content
    let actions: Actions
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    public init(
        _ title: String, detail: String, @ViewBuilder drawing: () -> Content = { EmptyView() },
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.detail = detail
        self.drawing = drawing()
        self.actions = actions()
    }

    /// The largest text has no room for the sign beside it.
    private var layout: AnyLayout {
        textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.small))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            layout {
                SignMark(.critical, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).narrow(.bandTitle).accessibilityAddTraits(.isHeader)
                    if !detail.isEmpty { Text(detail).font(TypeScale.detail).foregroundStyle(Tone.critical.muted) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, side)
            .accessibilityElement(children: .combine)
            drawing
            ButtonRow { actions }.padding(.horizontal, side)
        }
        .padding(.top, Spacing.medium)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Tone.critical.ink)
        .background(Palette.Field.critical)
        .environment(\.tone, .critical)
    }
}

/// The critical alert that nobody has, above the tab bar of the other tabs. Pressing its words opens the alert.
public struct AlertBar: View {
    let title: String
    let detail: String
    let isBusy: Bool
    let onOpen: () -> Void
    let onAcknowledge: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var textSize
    private var isLarge: Bool { textSize.isAccessibilitySize }

    /// Without `onAcknowledge` it only opens the alert.
    public init(
        _ title: String, detail: String, isBusy: Bool = false, onOpen: @escaping () -> Void,
        onAcknowledge: (() -> Void)?
    ) {
        self.title = title
        self.detail = detail
        self.isBusy = isBusy
        self.onOpen = onOpen
        self.onAcknowledge = onAcknowledge
    }

    public var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    // The largest text needs the room, also that of the button. The page of the alert has it.
                    if !isLarge { SignMark(.critical, size: 22) }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).font(TypeScale.label.weight(.semibold)).truncationMode(.middle)
                        ViewThatFits(in: .horizontal) {
                            Text(detail)
                            // Only how long, when there is no room for the rest.
                            Text(detail.prefix { $0 != "," })
                        }
                        .font(TypeScale.caption)
                        .foregroundStyle(Tone.critical.muted)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(isLarge ? 0.75 : 0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(AlertSign.critical.word), \(title), \(detail)")
            .accessibilityIdentifier("Red bar")
            if isLarge {
                Image(systemName: "chevron.forward").padding(.trailing, Spacing.medium).accessibilityHidden(true)
            } else if let onAcknowledge {
                Button(AlertAnswer.acknowledge.title, action: onAcknowledge).buttonStyle(SmallPill(isBusy: isBusy))
                    .fixedSize()
            }
        }
        // It grows only a little, or it would hide the page. A long press shows its words in large.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityShowsLargeContentViewer {
            Label("\(title), \(detail)", systemImage: "exclamationmark.octagon.fill")
        }
        .padding(5)
        .padding(.leading, 11)
        .frame(minHeight: 54)
        .foregroundStyle(Tone.critical.ink)
        .background(Palette.Field.critical, in: .capsule)
        .environment(\.tone, .critical)
    }
}

private struct SmallPill: ButtonStyle {
    let isBusy: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TypeScale.label.weight(.semibold))
            .foregroundStyle(Tone.critical.onAnswer)
            .opacity(isBusy ? 0 : 1)
            .overlay { if isBusy { ProgressView().tint(Tone.critical.onAnswer) } }
            .padding(.horizontal, Spacing.medium)
            .frame(minHeight: 44)
            .background(Tone.critical.answer, in: .capsule)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .allowsHitTesting(!isBusy)
    }
}

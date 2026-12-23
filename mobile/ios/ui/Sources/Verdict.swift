import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The sentence at the top of Home: how many, what and where. Below it since when, and who has it.
public struct Verdict: View {
    public enum Size: Sendable {
        case full
        /// For an old state, which may not look like news.
        case page
        /// For one device, or only warnings.
        case small
    }

    let title: String
    let detail: String
    let size: Size
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    public init(_ title: String, detail: String, size: Size = .full) {
        self.title = title
        self.detail = detail
        self.size = size
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(brokenBySense).narrow(style).accessibilityLabel(title).accessibilityAddTraits(.isHeader)
            if !detail.isEmpty { Text(detail).font(TypeScale.body).foregroundStyle(tone.muted) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, side)
        .accessibilityElement(children: .combine)
    }

    /// Keeps words together that a new line should start with, as in "offline at Porto".
    private var brokenBySense: String {
        let title = title.replacingOccurrences(of: "is offline, ", with: "is offline,\n")
        // There a line may be shorter than such a group.
        if textSize.isAccessibilitySize { return title }
        return ["offline at", "are online", "are open", "since "].reduce(title) {
            $0.replacingOccurrences(of: $1, with: $1.replacingOccurrences(of: " ", with: "\u{A0}"))
        }
    }

    private var style: NarrowStyle {
        switch size {
        case .full: .verdict
        case .page: .pageTitle
        case .small: .smallFault
        }
    }
}

/// The top of the page of an alert.
public struct AlertHeadline: View {
    let title: String
    let detail: String
    let sign: AlertSign
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    public init(_ title: String, detail: String, sign: AlertSign) {
        self.title = title
        self.detail = detail
        self.sign = sign
    }

    public var body: some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.small))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        layout {
            SignMark(sign, size: 33).padding(.top, 1)
            VStack(alignment: .leading, spacing: Spacing.small) {
                Text(title).narrow(.alertTitle).accessibilityAddTraits(.isHeader)
                if !detail.isEmpty { Text(detail).font(TypeScale.body).foregroundStyle(tone.muted) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, side)
        .accessibilityElement(children: .combine)
    }
}

/// The sign of an alert. Each one has its own form.
public struct SignMark: View {
    let sign: AlertSign
    let size: CGFloat
    @Environment(\.tone) private var tone
    @ScaledMetric private var scale = 1.0

    public init(_ sign: AlertSign, size: CGFloat = 22) {
        self.sign = sign
        self.size = size
    }

    public var body: some View {
        image
            .foregroundStyle(color)
            .frame(width: size * scale)
            .accessibilityLabel(sign.word)
    }

    @ViewBuilder private var image: some View {
        if sign == .snoozed {
            SnoozeSign(size: size * scale * 0.86)
        } else {
            Image(systemName: symbol).font(.system(size: size * scale * 0.86))
        }
    }

    private var symbol: String {
        switch sign {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        case .snoozed: "bell"
        case .resolved: "checkmark.circle"
        }
    }

    private var color: Color {
        switch sign {
        case .critical: tone.critical
        case .warning: tone.warning
        case .info, .snoozed, .resolved: tone.muted
        }
    }
}

/// A bell that sleeps. The system has no such symbol.
public struct SnoozeSign: View {
    let size: CGFloat

    public init(size: CGFloat) { self.size = size }

    public var body: some View {
        Image(systemName: "bell").font(.system(size: size)).overlay {
            Text(verbatim: "z").font(.system(size: size * 0.5, weight: .heavy)).offset(y: -size * 0.08)
        }
        .accessibilityHidden(true)
    }
}

/// The title of a part of a page, with a word to press at its end.
public struct SectionHeader<Trailing: View>: View {
    let title: String
    let trailing: Trailing
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    public init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    public var body: some View {
        let title = Text(title).narrow(.section).foregroundStyle(Palette.ink).accessibilityAddTraits(.isHeader)
        let trailing = trailing.font(TypeScale.label).foregroundStyle(Palette.brand)
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    title
                    trailing
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
                    title
                    Spacer(minLength: 0)
                    // The place for the finger does not move the rows below.
                    trailing.padding(.vertical, -12)
                }
            }
        }
        .padding(.horizontal, side)
        .padding(.top, Spacing.aboveSection)
        .padding(.bottom, Spacing.small)
    }
}

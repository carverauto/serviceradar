import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

extension EnvironmentValues {
    /// The tabs stand above the pages, in the place of a title.
    @Entry var isTablet = false
    @Entry var isCovered = false
}

/// The title of a page stands beside its buttons. A tablet has the tabs there, and the largest text has no room, so
/// the page begins with a title of its own.
@MainActor private func hasOwnTitle(_ isTablet: Bool, _ textSize: DynamicTypeSize) -> Bool {
    isTablet || textSize.isAccessibilitySize
}

/// The first thing on the first page of a tab. Nothing where the bar has the title.
struct PageTitle: View {
    let title: String
    @Environment(\.isTablet) private var isTablet
    @Environment(\.dynamicTypeSize) private var textSize

    init(_ title: String) { self.title = title }

    var body: some View {
        if hasOwnTitle(isTablet, textSize) {
            Text(title).narrow(.pageTitle).accessibilityAddTraits(.isHeader).padding(.bottom, Spacing.small)
        }
    }
}

private struct FirstPage: ViewModifier {
    let title: String
    @Environment(\.isTablet) private var isTablet
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.isCovered) private var isCovered

    private func mode(_ isOwn: Bool) -> ToolbarTitleDisplayMode {
        if Trial.on("rootInline") { return .inline }
        if Trial.on("rootLarge") { return .large }
        if Trial.on("rootAutomatic") { return .automatic }
        if Trial.on("covered"), isCovered { return .inline }
        return isOwn ? .inline : .inlineLarge
    }

    func body(content: Content) -> some View {
        let isOwn = hasOwnTitle(isTablet, textSize)
        content
            .navigationTitle(title)
            .unless("noRemoving") { $0.toolbar(removing: isOwn ? .title : nil) }
            .unless("noMode") { $0.toolbarTitleDisplayMode(mode(isOwn)) }
    }
}

extension View {
    /// The first page of a tab. It begins with `PageTitle`.
    func firstPage(_ title: String) -> some View { modifier(FirstPage(title: title)) }

    /// The rows of a page run out into the canvas before the tab bar, so that its words stay clear.
    func fadesAboveTabs() -> some View {
        overlay {
            GeometryReader { space in
                let bar = space.safeAreaInsets.bottom
                LinearGradient(
                    stops: [
                        .init(color: Palette.canvas.opacity(0), location: 0),
                        .init(color: Palette.canvas.opacity(0.94), location: 0.55),
                        .init(color: Palette.canvas, location: 1),
                    ], startPoint: .top, endPoint: .bottom
                )
                .frame(height: bar + 34)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A round button in the bar above a page. It is plain, because the glass of the system turns bright on red and green.
struct TopButton<Content: View>: ToolbarContent {
    let tone: Tone
    let content: Content

    init(tone: Tone = .canvas, @ViewBuilder content: () -> Content) {
        self.tone = tone
        self.content = content()
    }

    var body: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarTrailing) { button }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarTrailing) { button }
        }
    }

    private var button: some View { content.menuStyle(.button).buttonStyle(RoundStyle()).environment(\.tone, tone) }
}

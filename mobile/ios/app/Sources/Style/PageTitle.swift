import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

extension EnvironmentValues {
    /// The tabs stand above the pages, in the place of a title.
    @Entry var isTablet = false
    /// The page is the list of a tablet, which has what a row opens beside it.
    @Entry var isBesideDetail = false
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
    @Environment(\.isBesideDetail) private var isBesideDetail
    @Environment(\.dynamicTypeSize) private var textSize

    init(_ title: String) { self.title = title }

    var body: some View {
        if hasOwnTitle(isTablet, textSize), !isBesideDetail {
            Text(title).narrow(.pageTitle).accessibilityAddTraits(.isHeader).padding(.bottom, Spacing.small)
        }
    }
}

private struct FirstPage<Buttons: View>: ViewModifier {
    let title: String
    let buttons: Buttons
    @Environment(\.isTablet) private var isTablet
    @Environment(\.isBesideDetail) private var isBesideDetail
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.pageSide) private var side

    func body(content: Content) -> some View {
        let isOwn = hasOwnTitle(isTablet, textSize)
        if isBesideDetail {
            // The bar of the system has no room for its buttons below the tabs.
            content.safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 10) {
                    Text(title).narrow(.pageTitle).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    buttons.menuStyle(.button).buttonStyle(RoundStyle())
                }
                .padding(.horizontal, side)
                .padding(.vertical, 6)
                .background(Palette.canvas)
            }
            .toolbar(.hidden, for: .navigationBar)
        } else {
            content
                .navigationTitle(title)
                .toolbar(removing: isOwn ? .title : nil)
                .toolbarTitleDisplayMode(isOwn ? .inline : .inlineLarge)
                .toolbar { if Buttons.self != EmptyView.self { TopButton { HStack(spacing: 10) { buttons } } } }
        }
    }
}

extension View {
    /// The first page of a tab. It begins with `PageTitle`, and has its buttons beside the title.
    func firstPage(_ title: String, @ViewBuilder buttons: () -> some View = { EmptyView() }) -> some View {
        modifier(FirstPage(title: title, buttons: buttons()))
    }

    /// The rows of a page run out into the canvas before the tab bar, so that its words stay clear.
    func fadesAboveTabs(_ fades: Bool = true) -> some View {
        overlay {
            if fades {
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

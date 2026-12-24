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

/// A page below another one. It begins with its title, which the bar has once that is out of sight.
struct TitledPage<Content: View>: View {
    let title: String
    let content: Content
    @State private var headHeight: CGFloat = 0
    @State private var isHeadGone = false
    @Environment(\.pageSide) private var side

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title).narrow(.pageTitle).lineLimit(1).minimumScaleFactor(0.55).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, side)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        headHeight = $0
                    }
                content
            }
            .padding(.bottom, Spacing.large)
        }
        .onScrollGeometryChange(for: Bool.self) { space in
            space.contentOffset.y + space.contentInsets.top > max(1, headHeight)
        } action: {
            isHeadGone = $1
        }
        .background(Palette.canvas)
        .fullWidth()
        .navigationTitle(isHeadGone ? title : "")
        .navigationBarTitleDisplayMode(.inline)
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
                .hidesTitle(isOwn)
                .toolbarTitleDisplayMode(isOwn ? .inline : .inlineLarge)
                .toolbar { if Buttons.self != EmptyView.self { TopButton { HStack(spacing: 10) { buttons } } } }
        }
    }
}

/// On a phone, something empty has the place of the title. With `toolbar(removing:)` on Home, iOS 26.5 leaves the tab
/// bar on the screen in the tabs that show a title, even if `toolbar(_:for:)` hides it there. On a tablet, where the
/// tab bar always stays, an item in the middle would get a row of its own.
private struct HiddenTitle: ViewModifier {
    let isHidden: Bool
    @Environment(\.isTablet) private var isTablet

    func body(content: Content) -> some View {
        content
            .toolbar(removing: isHidden && isTablet ? .title : nil)
            .toolbar {
                if isHidden, !isTablet {
                    if #available(iOS 26, *) {
                        ToolbarItem(placement: .principal) { nothing }.sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .principal) { nothing }
                    }
                }
            }
    }

    private var nothing: some View { Color.clear.frame(width: 0, height: 0).accessibilityHidden(true) }
}

extension View {
    /// Keeps the title of a page out of the bar.
    func hidesTitle(_ isHidden: Bool = true) -> some View { modifier(HiddenTitle(isHidden: isHidden)) }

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

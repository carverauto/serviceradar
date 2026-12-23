import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

extension View {
    /// A list or a form without cards: rows on the canvas with a hairline between them.
    func screenBackground() -> some View { modifier(PageList()) }

    /// The rows of such a list.
    func pageRows() -> some View { modifier(PageRows()) }

    /// Wide pages have more space at their sides. For a whole window, sheet or column.
    func pageSides() -> some View { modifier(PageSides()) }

    /// Pictures take the whole width of a tablet, so the words below them do not move away from its edge as on other
    /// pages. Inside of `pageSides`.
    func pictureSides() -> some View { modifier(PictureSides()) }

    /// A page takes the whole width, also beside the camera of a phone on its side. Its words keep away from there
    /// with `pageSide`.
    func fullWidth() -> some View { ignoresSafeArea(.container, edges: .horizontal) }
}

private struct PageList: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Palette.canvas)
            .environment(\.defaultMinListRowHeight, 44)
            .fullWidth()
    }
}

private struct PageRows: ViewModifier {
    @Environment(\.pageSide) private var side

    func body(content: Content) -> some View {
        content
            .listRowBackground(Palette.canvas)
            .listRowInsets(EdgeInsets(top: Spacing.small, leading: side, bottom: Spacing.small, trailing: side))
            .listRowSeparatorTint(Palette.line)
            .listSectionSeparator(.hidden, edges: .top)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
    }
}

private struct PageSides: ViewModifier {
    /// Longer lines are hard to read.
    private static let mostWidth: CGFloat = 760

    private struct Room: Equatable {
        var width: CGFloat = 0
        /// Beside it, on a phone on its side.
        var inset: CGFloat = 0
    }

    @State private var room = Room()
    @Environment(\.horizontalSizeClass) private var width

    func body(content: Content) -> some View {
        content
            .environment(\.pageSide, side)
            .onGeometryChange(for: Room.self) {
                Room(width: $0.size.width, inset: max($0.safeAreaInsets.leading, $0.safeAreaInsets.trailing))
            } action: {
                room = $0
            }
    }

    private var side: CGFloat {
        let least = width == .regular ? Spacing.wideSide : Spacing.side
        return room.inset + max(least, (room.width - Self.mostWidth) / 2)
    }
}

private struct PictureSides: ViewModifier {
    @Environment(\.pageSide) private var side
    @Environment(\.isTablet) private var isTablet

    func body(content: Content) -> some View {
        content.environment(\.pageSide, isTablet ? min(side, Spacing.wideSide) : side)
    }
}

/// A part of a list with its title. The title moves away with its rows.
struct PageSection<Content: View>: View {
    let title: String?
    let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Section {
            if let title {
                Text(title).narrow(.section)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, Spacing.medium)
                    .listRowSeparator(.hidden)
            }
            content
        }
        .listSectionSeparator(.hidden)
    }
}

import SwiftUI

/// Puts views into two columns, each into the one that ends higher up. So they are read from the top to the bottom.
struct TwoColumns: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let places = places(subviews, width)
        return CGSize(width: width, height: places.map { $0.y + $0.height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let column = ProposedViewSize(width: bounds.width / 2, height: nil)
        for (view, place) in zip(subviews, places(subviews, bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: column)
        }
    }

    private func places(_ subviews: Subviews, _ width: CGFloat) -> [(x: CGFloat, y: CGFloat, height: CGFloat)] {
        var ends: (CGFloat, CGFloat) = (0, 0)
        return subviews.map { view in
            let height = view.sizeThatFits(ProposedViewSize(width: width / 2, height: nil)).height
            let isFirst = ends.0 <= ends.1
            let place = (x: isFirst ? 0 : width / 2, y: isFirst ? ends.0 : ends.1, height: height)
            if isFirst { ends.0 += height } else { ends.1 += height }
            return place
        }
    }
}

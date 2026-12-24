import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// Places each panel at its layout. A row grows when the content in it needs more room.
struct PanelGrid: Layout {
    let layouts: [PanelLayout]

    private static let rowHeight = 56.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1024, height: 0)).width
        return CGSize(width: width, height: CGFloat(rowLines(in: width, subviews).last ?? 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let lines = rowLines(in: bounds.width, subviews)
        for (layout, subview) in zip(layouts, subviews) {
            let top = CGFloat(lines[layout.y])
            let bottom = CGFloat(lines[layout.y + layout.height])
            let left = CGFloat(layout.x) * column(in: bounds.width)
            subview.place(
                at: CGPoint(x: bounds.minX + left, y: bounds.minY + top), anchor: .topLeading,
                proposal: ProposedViewSize(
                    width: panelWidth(layout, in: bounds.width),
                    height: bottom - top - Spacing.medium))
        }
    }

    private func column(in width: CGFloat) -> CGFloat {
        (width + Spacing.medium) / CGFloat(PanelLayout.columns)
    }

    private func panelWidth(_ layout: PanelLayout, in width: CGFloat) -> CGFloat {
        max(CGFloat(layout.width) * column(in: width) - Spacing.medium, 0)
    }

    private func rowLines(in width: CGFloat, _ subviews: Subviews) -> [Double] {
        let needed = zip(layouts, subviews).map { layout, subview in
            let size = subview.sizeThatFits(ProposedViewSize(width: panelWidth(layout, in: width), height: nil))
            return Double(size.height + Spacing.medium)
        }
        return layouts.gridLines(needed: needed, rowHeight: Self.rowHeight)
    }
}

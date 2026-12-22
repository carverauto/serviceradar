import SwiftUI

/// Puts views next to each other, and on a new line when there is no more room.
struct FlowLayout: Layout {
    let spacing: CGFloat
    let lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, in: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, in: bounds.width).frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, in width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var place = CGPoint.zero
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // Long text wraps instead of leaving the screen.
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if place.x > 0, place.x + size.width > width {
                place = CGPoint(x: 0, y: place.y + lineHeight + lineSpacing)
                lineHeight = 0
            }
            frames.append(CGRect(origin: place, size: size))
            place.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, place.x - spacing)
        }
        return (CGSize(width: widest, height: place.y + lineHeight), frames)
    }
}

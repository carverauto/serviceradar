import ServiceRadarDesign
import SwiftUI

/// A bar on its track, both ends from 0 at the left to 1 at the right. The text next to it says
/// the value.
struct BarTrack: View {
    let start: Double
    let end: Double
    let color: Color

    var body: some View {
        ZStack {
            Capsule().fill(Palette.subtle)
            Segment(start: start, end: end).fill(color)
        }
        .frame(height: 8)
    }

    private struct Segment: Shape {
        let start: Double
        let end: Double

        func path(in rect: CGRect) -> Path {
            guard end > start else { return Path() }
            let bar = CGRect(
                x: rect.minX + rect.width * CGFloat(start), y: rect.minY, width: rect.width * CGFloat(end - start),
                height: rect.height)
            return Path(roundedRect: bar, cornerRadius: min(bar.width, bar.height) / 2)
        }
    }
}

import ServiceRadarDesign
import SwiftUI

/// How much of a whole is used. The number stands beside it.
public struct LoadBar: View {
    let part: Double
    @Environment(\.tone) private var tone

    /// `part` is from 0 to 1.
    public init(_ part: Double) { self.part = part }

    public var body: some View {
        Canvas { context, size in
            let end = part > 0 ? max(2, min(1, part) * size.width) : 0
            context.bar(end, size.height / 2 - 0.5, size.width - end, 1, tone.line)
            context.bar(0, 0, end, size.height, Palette.chart[0], radius: Radius.bar)
        }
        .frame(height: 12)
        .accessibilityHidden(true)
    }
}

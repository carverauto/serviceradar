import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The devices of a site beside each other. The words beside it say the numbers.
public struct SiteTicks: View {
    let bar: SiteBar
    let most: Int
    let isQuiet: Bool
    @Environment(\.tone) private var tone

    /// `most` is how many ticks fill the width, so that sites can be compared. A quiet one is small, for a site without
    /// trouble.
    public init(_ bar: SiteBar, most: Int, isQuiet: Bool = false) {
        self.bar = bar
        self.most = most
        self.isQuiet = isQuiet
    }

    public var body: some View {
        Canvas { context, size in
            switch bar {
            case .ticks(let offline, let unknown, let online):
                draw(context, size, [(.offline, offline), (.unknown, unknown), (.online, online)])
            case .shares(let offline, let unknown): draw(context, size, offline: offline, unknown: unknown)
            }
        }
        .frame(height: isQuiet ? 9 : 17)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ parts: [(UptimeStrip.State, Int)]) {
        // A few devices are no reason for wide blocks.
        let pitch = min(size.width / Double(max(most, 1)), 13)
        let high = boxHeight(size)
        let states = parts.flatMap { Array(repeating: $0.0, count: $0.1) }
        for (index, state) in states.enumerated() {
            let x = Double(index) * pitch
            switch state {
            case .offline: context.bar(x, 0, pitch - 1.6, size.height, tone.critical, radius: 1.5)
            case .unknown:
                let box = CGRect(x: x + 0.75, y: (size.height - high) / 2, width: pitch - 3.1, height: high)
                context.stroke(Path(roundedRect: box, cornerRadius: 1.5), with: .color(tone.ink), lineWidth: 1.5)
            case .online: context.bar(x, size.height / 2 - 4, 2, 8, tone.outline)
            }
        }
    }

    /// With its line it has room in a quiet row, too.
    private func boxHeight(_ size: CGSize) -> Double { min(12, size.height - 1.5) }

    private func draw(_ context: GraphicsContext, _ size: CGSize, offline: Double, unknown: Double) {
        let red = offline > 0 ? max(3, offline * size.width) : 0
        let open = unknown > 0 ? max(4, unknown * size.width) : 0
        context.bar(0, 0, red, size.height, tone.critical, radius: 1.5)
        let start = red + (red > 0 ? 2 : 0)
        if open > 0 {
            let high = boxHeight(size)
            let box = CGRect(x: start + 0.75, y: (size.height - high) / 2, width: max(open - 1.5, 1), height: high)
            context.hatch(box, tone.outline)
            context.stroke(Path(roundedRect: box, cornerRadius: 1.5), with: .color(tone.ink), lineWidth: 1.5)
        }
        let rest = start + open + (open > 0 ? 2 : 0)
        context.bar(rest, size.height / 2 - 1.5, size.width - rest, 3, tone.outline, radius: 1.5)
    }
}

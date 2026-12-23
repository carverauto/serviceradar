import ServiceRadarDrawing
import SwiftUI

/// The strokes that all drawings share.
extension GraphicsContext {
    func bar(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ color: Color, radius: Double = 0) {
        guard width > 0, height > 0 else { return }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        fill(Path(roundedRect: rect, cornerRadius: min(radius, width / 2, height / 2)), with: .color(color))
    }

    func line(_ from: CGPoint, _ to: CGPoint, _ color: Color, width: Double = 1.5, dash: [CGFloat] = []) {
        stroke(Path { $0.addLines([from, to]) }, with: .color(color), style: StrokeStyle(lineWidth: width, dash: dash))
    }

    func curve(_ points: [CGPoint], _ color: Color, width: Double) {
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        stroke(Path { $0.addLines(points) }, with: .color(color), style: style)
    }

    func dot(_ center: CGPoint, _ radius: Double, _ color: Color) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        fill(Path(ellipseIn: rect), with: .color(color))
    }

    /// This is not known.
    public func hatch(_ block: CGRect, _ color: Color) {
        var context = self
        context.clip(to: Path(block))
        for x in stride(from: block.minX - block.height, to: block.maxX, by: 5) {
            context.line(CGPoint(x: x, y: block.maxY), CGPoint(x: x + block.height, y: block.minY), color)
        }
    }

    /// A cross in a drawing, such as for a device that does not answer.
    func cross(_ center: CGPoint, _ size: Double, _ color: Color, width: Double = 2) {
        for side in [-size, size] {
            let from = CGPoint(x: center.x - size, y: center.y - side)
            line(from, CGPoint(x: center.x + size, y: center.y + side), color, width: width)
        }
    }

    /// The width of a text on one line.
    func width(_ text: Text) -> Double {
        resolve(text).measure(in: CGSize(width: Double.infinity, height: .infinity)).width
    }

    /// Leaves out the middle of a name that does not fit.
    func fitted(_ name: String, in width: Double, _ style: (String) -> Text) -> Text {
        var length = name.count
        var text = style(name)
        while length > 4, self.width(text) > width {
            length -= 1
            text = style(shortened(name, to: length))
        }
        return text
    }
}

/// A drawing is one thing for VoiceOver, and in the largest text sizes it is only its sentence. Time runs from left
/// to right in every language.
struct Drawing<Content: View>: View {
    let sentence: String
    let content: Content
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.pageSide) private var side

    init(_ sentence: String, @ViewBuilder content: () -> Content) {
        self.sentence = sentence
        self.content = content()
    }

    var body: some View {
        if textSize.isAccessibilitySize {
            Text(sentence).padding(.horizontal, side).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            content
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(sentence)
                .accessibilityAddTraits(.isImage)
        }
    }
}

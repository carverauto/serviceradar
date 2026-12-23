import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The ports of a device as they are on its front: how much each one carries, and which ones are down.
public struct PortFaceView: View {
    private static let gap = 5.0
    private static let tileHeight = 30.0

    let ports: [(number: String, mark: PortFace.Mark)]
    let sentence: String
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @ScaledMetric(relativeTo: .footnote) private var number = 18
    @State private var width: CGFloat = 0

    /// `sentence` is for VoiceOver.
    public init(_ ports: [(number: String, mark: PortFace.Mark)], sentence: String) {
        self.ports = ports
        self.sentence = sentence
    }

    public var body: some View {
        let face = PortFace(ports, columns: width > 700 ? 24 : 12)
        let bank = 2 * number + 2 * Self.tileHeight + Self.gap
        Drawing(sentence) {
            Canvas { context, size in
                let pitch = min((size.width + Self.gap) / Double(face.columns), 44)
                for tile in face.tiles {
                    let y =
                        Double(tile.bank) * (bank + Self.gap) + number
                        + Double(tile.row) * (Self.tileHeight + Self.gap)
                    let rect = CGRect(
                        x: Double(tile.column) * pitch, y: y, width: pitch - Self.gap, height: Self.tileHeight)
                    draw(tile, rect, context)
                }
            }
            .frame(height: Double(face.banks) * (bank + Self.gap) - Self.gap)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                width = $0
            }
            .padding(.horizontal, side)
        }
    }

    private func draw(_ tile: PortFace.Tile, _ rect: CGRect, _ context: GraphicsContext) {
        let shape = Path(roundedRect: rect, cornerRadius: 4)
        switch tile.mark {
        case .used(let load):
            context.fill(shape, with: .color(tone.outline.opacity(0.34)))
            drawLoad(load, rect, context)
        case .errors(let load):
            context.fill(shape, with: .color(tone.outline.opacity(0.34)))
            drawLoad(load, rect, context)
            let frame = Path(roundedRect: rect.insetBy(dx: 0.6, dy: 0.6), cornerRadius: 4)
            context.stroke(frame, with: .color(tone.warning), lineWidth: 2.4)
            context.bar(rect.midX - 1.25, rect.minY + 6, 2.5, 7.5, tone.warning, radius: 1)
            context.dot(CGPoint(x: rect.midX, y: rect.minY + 17), 1.5, tone.warning)
        case .down:
            context.fill(shape, with: .color(tone.critical))
            context.cross(CGPoint(x: rect.midX, y: rect.midY), 5, .white, width: 2.2)
        case .free:
            let frame = Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 3.5)
            context.stroke(frame, with: .color(tone.outline.opacity(0.7)), lineWidth: 1.2)
        case .unknown:
            context.drawLayer { layer in
                layer.clip(to: shape)
                layer.hatch(rect, tone.outline)
            }
        }
        if let number = tile.number {
            let text = Text(number).font(TypeScale.caption).foregroundStyle(tone.muted)
            let y = tile.row == 0 ? rect.minY - self.number / 2 : rect.maxY + self.number / 2
            context.draw(text, at: CGPoint(x: rect.midX, y: y))
        }
    }

    /// From the bottom. Nothing when it is not known.
    private func drawLoad(_ load: Double?, _ rect: CGRect, _ context: GraphicsContext) {
        guard let load else { return }
        let height = max(3, load * (rect.height - 8))
        context.bar(rect.minX + 3.5, rect.maxY - 4 - height, rect.width - 7, height, tone.ink, radius: 1.5)
    }
}

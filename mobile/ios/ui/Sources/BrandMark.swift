import ServiceRadarDesign
import SwiftUI

/// The mark of ServiceRadar, in the same forms as the app icon.
public struct BrandMark: View {
    public enum Ground: Sendable {
        /// The app icon in small, for the canvas.
        case tile
        /// Without the square, for a red or green field.
        case field
    }

    let ground: Ground
    let size: CGFloat
    /// How far the wedge has turned from its place.
    let turn: Angle

    public init(_ ground: Ground, size: CGFloat = 32, turn: Angle = .zero) {
        self.ground = ground
        self.size = size
        self.turn = turn
    }

    public var body: some View {
        ZStack {
            if ground == .tile { tileColor(light: 0x0B7A48, dark: 0x0B1A1C) }
            Circle().fill(outer).frame(width: 840 * unit)
            Circle().fill(inner).frame(width: 474.6 * unit)
            Wedge().fill(ground == .tile ? tileColor(light: 0xFFFFFF, dark: 0x5AD69B) : .white)
                .frame(width: 840 * unit, height: 840 * unit)
                .rotationEffect(turn)
            Circle().fill(.white).frame(width: 141.2 * unit)
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: ground == .tile ? size * 0.225 : 0, style: .continuous))
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private var outer: Color {
        ground == .tile ? tileColor(light: 0x0A653B, dark: 0x15332C) : .black.opacity(0.22)
    }

    private var inner: Color {
        ground == .tile ? tileColor(light: 0x064C2C, dark: 0x245A47) : .black.opacity(0.32)
    }

    /// The icon is drawn on 1024 units. A field shows only its largest circle.
    private var unit: CGFloat { size / (ground == .tile ? 1024 : 840) }
}

private struct Wedge: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addArc(
            center: center, radius: rect.width / 2, startAngle: .radians(atan2(-157.3, 389.4)),
            endAngle: .radians(atan2(-389.4, 157.3)), clockwise: true)
        path.closeSubpath()
        return path
    }
}

/// The colours of the icon. They belong to the mark and are no tokens.
private func tileColor(light: UInt32, dark: UInt32) -> Color {
    Color(
        uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        })
}

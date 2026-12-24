import Foundation

/// The colour names a map layer may use.
public enum MapColorName: String, Sendable {
    case ok, warning, critical, unknown, brand, ink, muted
}

/// The colours of one theme, as `#rrggbb`.
///
/// The names and values are those of mobile/design/tokens.json; a status name stands for its foreground colour.
/// They are copies, because the generated tokens hold SwiftUI colours. A test compares them.
public struct MapPalette: Equatable, Sendable {
    public let isDark: Bool
    public let ok: String
    public let warning: String
    public let critical: String
    public let unknown: String
    public let brand: String
    public let onBrand: String
    public let ink: String
    public let muted: String
    public let surface: String
    public let subtle: String
    public let outline: String

    public init(
        isDark: Bool, ok: String, warning: String, critical: String, unknown: String, brand: String, onBrand: String,
        ink: String, muted: String, surface: String, subtle: String, outline: String
    ) {
        self.isDark = isDark
        self.ok = ok
        self.warning = warning
        self.critical = critical
        self.unknown = unknown
        self.brand = brand
        self.onBrand = onBrand
        self.ink = ink
        self.muted = muted
        self.surface = surface
        self.subtle = subtle
        self.outline = outline
    }

    public subscript(name: MapColorName) -> String {
        switch name {
        case .ok: ok
        case .warning: warning
        case .critical: critical
        case .unknown: unknown
        case .brand: brand
        case .ink: ink
        case .muted: muted
        }
    }

    /// The colour for text on `fill`: whichever of the light and the dark text colour stands out more.
    public func text(on fill: String) -> String {
        contrast(onBrand, fill) >= contrast(ink, fill) ? onBrand : ink
    }

    public static let light = MapPalette(
        isDark: false, ok: "#0a7043", warning: "#8a5300", critical: "#c23b42", unknown: "#5d6977", brand: "#076b3e",
        onBrand: "#f8fffb", ink: "#0b1720", muted: "#5d6977", surface: "#fcfdfd", subtle: "#eff4f1",
        outline: "#74877e")

    public static let dark = MapPalette(
        isDark: true, ok: "#74dfa6", warning: "#f1ca78", critical: "#f2666b", unknown: "#aab8b2", brand: "#3ecf87",
        onBrand: "#062b1a", ink: "#edf5f1", muted: "#aab8b2", surface: "#10191d", subtle: "#17252a",
        outline: "#6d8077")
}

/// The WCAG 2 contrast ratio.
private func contrast(_ first: String, _ second: String) -> Double {
    let (a, b) = (luminance(first), luminance(second))
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

/// Black for anything that is not `#rrggbb`.
private func luminance(_ color: String) -> Double {
    let rgb = color.isHexColor ? UInt32(color.dropFirst(), radix: 16) ?? 0 : 0
    func channel(_ shift: UInt32) -> Double {
        let value = Double(rgb >> shift & 0xFF) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
}

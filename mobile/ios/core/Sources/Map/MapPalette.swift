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
    public let land: String
    public let border: String
    public let sea: String

    public init(
        isDark: Bool, ok: String, warning: String, critical: String, unknown: String, brand: String, onBrand: String,
        ink: String, muted: String, surface: String, land: String, border: String, sea: String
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
        self.land = land
        self.border = border
        self.sea = sea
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
        isDark: false, ok: "#08683f", warning: "#7e4e00", critical: "#b4232f", unknown: "#4a5d62", brand: "#08683f",
        onBrand: "#ffffff", ink: "#0c1d22", muted: "#4a5d62", surface: "#fcfdfd", land: "#f7faf9",
        border: "#c2cfd0", sea: "#d5e2e4")

    public static let dark = MapPalette(
        isDark: true, ok: "#5ad69b", warning: "#f2c266", critical: "#ff8f8c", unknown: "#a6b9ba", brand: "#5ad69b",
        onBrand: "#06291a", ink: "#eaf2f0", muted: "#a6b9ba", surface: "#17272d", land: "#22383f",
        border: "#3a5660", sea: "#0e1d23")
}

/// The WCAG 2 contrast ratio.
private func contrast(_ first: String, _ second: String) -> Double {
    let (a, b) = (luminance(first), luminance(second))
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

private func luminance(_ color: String) -> Double {
    let rgb = UInt32(color.dropFirst(), radix: 16) ?? 0
    func channel(_ shift: UInt32) -> Double {
        let value = Double(rgb >> shift & 0xFF) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
}

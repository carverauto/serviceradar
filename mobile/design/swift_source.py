"""Writes the tokens as SwiftUI constants."""

from source_text import HEADER, block, camel

COLOR_SUPPORT = """\
extension Color {
    fileprivate init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { UIColor(rgb: $0.userInterfaceStyle == .dark ? dark : light) })
    }
}

extension UIColor {
    fileprivate convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
"""


def write(tokens: dict) -> str:
    return "\n\n".join(
        [
            HEADER,
            "import SwiftUI\nimport UIKit",
            _palette(tokens),
            "/// System text styles, so text follows the size the user chose.\n" + _type_scale(tokens["type"]),
            _sizes("Spacing", tokens["spacing"]),
            _sizes("Radius", tokens["radius"]),
            "/// Show the word or the symbol with the colour, never the colour alone.\n" + _status(tokens["status"]),
            COLOR_SUPPORT,
        ]
    )


def _color(color: dict) -> str:
    return "Color(light: 0x{}, dark: 0x{})".format(color["light"][1:].upper(), color["dark"][1:].upper())


def _palette(tokens: dict) -> str:
    colors = [f"public static let {camel(name)} = {_color(color)}" for name, color in tokens["colors"].items()]
    chart = block("public static let chart: [Color] = [", [f"{_color(color)}," for color in tokens["chart"]], "]")
    return block("public enum Palette {", [*colors, "", "/// Colours for chart series, in order.", chart])


def _type_scale(styles: dict) -> str:
    return block(
        "public enum TypeScale {",
        [
            f"public static let {camel(name)} = Font.system(.{style['ios_style']}, weight: .{style['weight']})"
            for name, style in styles.items()
        ],
    )


def _sizes(name: str, sizes: dict) -> str:
    return block(
        f"public enum {name} {{", [f"public static let {camel(size)}: CGFloat = {sizes[size]}" for size in sizes]
    )


def _status(statuses: dict) -> str:
    def property_of(declaration, value):
        cases = [f"case .{name}: {value(status)}" for name, status in statuses.items()]
        return block(f"public var {declaration} {{", [block("switch self {", cases)])

    return block(
        "public enum Status: CaseIterable, Sendable {",
        [
            *(f"case {name}" for name in statuses),
            "",
            property_of("word: String", lambda status: f'"{status["word"]}"'),
            "",
            "/// An SF Symbol name.",
            property_of("symbol: String", lambda status: f'"{status["sf_symbol"]}"'),
            "",
            property_of("foreground: Color", lambda status: _color(status["foreground"])),
            "",
            property_of("background: Color", lambda status: _color(status["background"])),
        ],
    )

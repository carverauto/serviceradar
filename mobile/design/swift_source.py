"""Writes the tokens as SwiftUI constants."""

from source_text import HEADER, block, camel, rgba
from tokens import COLOR_GROUPS

COLOR_SUPPORT = """\
extension Color {
    fileprivate init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { UIColor(rgba: $0.userInterfaceStyle == .dark ? dark : light) })
    }
}

extension UIColor {
    fileprivate convenience init(rgba: UInt32) {
        self.init(
            red: CGFloat(rgba >> 24) / 255, green: CGFloat(rgba >> 16 & 0xFF) / 255,
            blue: CGFloat(rgba >> 8 & 0xFF) / 255, alpha: CGFloat(rgba & 0xFF) / 255)
    }
}
"""

# SF Pro has a width between condensed and usual, about 83 percent, which a text style can take.
NARROW_WIDTH = ".width(Font.Width(-0.1))"


def write(tokens: dict) -> str:
    return "\n\n".join(
        [
            HEADER,
            "import SwiftUI\nimport UIKit",
            _palette(tokens),
            "/// System text styles, so text follows the size the user chose.\n" + _type_scale(tokens["type"]),
            _narrow(tokens["narrow"]),
            _sizes("Spacing", tokens["spacing"]),
            _sizes("Radius", tokens["radius"]),
            "/// Show the word or the symbol with the colour, never the colour alone.\n" + _status(tokens["status"]),
            COLOR_SUPPORT,
        ]
    )


def _color(color: dict) -> str:
    return f"Color(light: 0x{rgba(color['light'])}, dark: 0x{rgba(color['dark'])})"


def _constants(colors: dict) -> list[str]:
    return [f"public static let {camel(name)} = {_color(color)}" for name, color in colors.items()]


def _palette(tokens: dict) -> str:
    chart = block("public static let chart: [Color] = [", [f"{_color(color)}," for color in tokens["chart"]], "]")
    groups = [
        row
        for group in COLOR_GROUPS
        for row in ("", block(f"public enum {group.capitalize()} {{", _constants(tokens[group])))
    ]
    rows = [*_constants(tokens["colors"]), "", "/// Colours for chart series, in order.", chart, *groups]
    return block("public enum Palette {", rows)


def _type_scale(styles: dict) -> str:
    def font(style):
        width = NARROW_WIDTH if style["width"] < 100 else ""
        return f"Font.system(.{style['ios_style']}, weight: .{style['weight']}){width}"

    return block(
        "public enum TypeScale {",
        [f"public static let {camel(name)} = {font(style)}" for name, style in styles.items()],
    )


def _narrow(styles: dict) -> str:
    return block(
        "extension NarrowStyle {",
        [
            f"public static let {camel(name)} = NarrowStyle("
            f"size: {style['size']}, line: {style['line']}, width: {style['width']}, "
            f"relativeTo: .{style['ios_style']})"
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
            "/// For text and symbols.",
            property_of("foreground: Color", lambda status: _color(status["foreground"])),
            "",
            property_of("background: Color", lambda status: _color(status["background"])),
            "",
            "/// For bars, edges and other marks without text. White stands out on the red one.",
            property_of("fill: Color", lambda status: _color(status["fill"])),
        ],
    )

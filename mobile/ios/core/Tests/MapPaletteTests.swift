import Foundation
import ServiceRadarCore
import Testing

/// The app draws its maps with these copies, so a change of the design tokens has to reach them.
@Test(arguments: ["light", "dark"])
func aMapHasTheColoursOfTheApp(theme: String) throws {
    let tokens = try JSONDecoder().decode(
        Tokens.self, from: Data(contentsOf: URL(fileURLWithPath: "design/tokens.json")))
    func color(_ name: String) throws -> String { try #require(tokens.colors[name]?[theme]) }
    func map(_ name: String) throws -> String { try #require(tokens.map[name]?[theme]) }
    func status(_ name: String) throws -> String { try #require(tokens.status[name]?.foreground[theme]) }
    let expected = MapPalette(
        isDark: theme == "dark", ok: try status("ok"), warning: try status("warning"),
        critical: try status("critical"), unknown: try status("unknown"), brand: try color("brand"),
        onBrand: try color("on_brand"), ink: try color("ink"), muted: try color("muted"),
        surface: try color("surface"), land: try map("land"), border: try map("border"), sea: try map("sea"))
    #expect((theme == "dark" ? MapPalette.dark : .light) == expected)
}

private struct Tokens: Decodable {
    struct Status: Decodable {
        let foreground: [String: String]
    }

    let colors: [String: [String: String]]
    let map: [String: [String: String]]
    let status: [String: Status]
}

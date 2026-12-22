import Foundation
import ServiceRadarCore
import Testing

struct MapDrawingTests {
    @Test func onlyLayersWithNewRowsAreWorkedOutAgain() throws {
        let sites = try rows("sites")
        let before = try drawing([sites, rows("links")], .light, nil)
        let after = try drawing([sites, rows("links")], .light, before)
        #expect(before.layers[0] === after.layers[0])
        #expect(before.layers[1] !== after.layers[1])
    }

    @Test func aThemeChangeRecoloursEveryLayer() throws {
        let sites = try rows("sites")
        let before = try drawing([sites], .light, nil)
        let after = try drawing([sites], .dark, before)
        #expect(after.layers[0].features.geoJSON.contains(MapPalette.dark.brand))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func valuesThatAreNotNumbersAreNeitherShownNorSummed(value: Double) throws {
        let layers = """
            [{"id": "names", "type": "text", "position": ["x", "y"], "text_field": "value"},
             {"id": "sites", "type": "scatterplot", "position": ["value", "y"]},
             {"id": "sums", "type": "scatterplot", "position": ["x", "y"], "radius_field": "value",
              "cluster": {"aggregate_fields": ["value"]}}]
            """
        let features = try JSONDecoder().decode([MapLayer].self, from: Data(layers.utf8)).map {
            MapFeatures(layer: $0, rows: OneRow(other: value), palette: .light)
        }
        #expect(features[0].bounds == nil)
        #expect(features[1].bounds == nil)
        #expect(features[2].geoJSON.contains(#""radius":5.0,"sum0":0.0}"#))
    }

    private func drawing(
        _ layers: [MapLayerRows], _ palette: MapPalette, _ previous: MapDrawing?
    ) throws -> MapDrawing {
        try MapDrawing(layers: layers, palette: palette, assets: "file:///map", previous: previous)
    }

    private func rows(_ id: String) throws -> MapLayerRows {
        let layer = #"{"id": "\#(id)", "type": "scatterplot", "position": ["x", "y"], "fill_color": "brand"}"#
        return MapLayerRows(layer: try JSONDecoder().decode(MapLayer.self, from: Data(layer.utf8)), rows: OneRow())
    }
}

private struct OneRow: MapRows {
    let count = 1
    /// What the field "value" has.
    var other = 8.0

    func value(_ field: String, _ row: Int) -> JSONValue { .number(field == "value" ? other : 8) }
}

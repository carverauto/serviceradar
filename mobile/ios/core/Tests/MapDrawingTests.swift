import Foundation
import ServiceRadarCore
import Synchronization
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

    @Test func aDrawingWaitsForTheOneBeforeAndTakesOverItsLayers() async throws {
        let drawer = MapDrawer()
        let slow = SlowRow()
        let sites = try rows("sites", slow)
        let first = Task { try await drawer.draw(layers: [sites], palette: .light, tiles: nil, assets: "") }
        while slow.reads == 0 { try await Task.sleep(for: .milliseconds(1)) }
        // The next layer arrives. Nobody waits for the first drawing any more, but it cannot be stopped.
        first.cancel()
        let both = [sites, try rows("links")]
        let second = Task { try await drawer.draw(layers: both, palette: .light, tiles: nil, assets: "") }
        // Long enough for a second drawing of the same rows to begin.
        try await Task.sleep(for: .milliseconds(100))
        slow.goOn()
        #expect(try await second.value.layers.map(\.source) == both)
        #expect(slow.reads == 1)
    }

    @Test func aTapGoesThroughLayersWithoutDetails() throws {
        let json = """
            [{"id": "links", "type": "line", "source_position": ["x", "y"], "target_position": ["x", "y"],
              "sheet": {"title_field": "name"}},
             {"id": "groups", "type": "scatterplot", "position": ["x", "y"], "cluster": {}},
             {"id": "sites", "type": "scatterplot", "position": ["x", "y"], "cluster": {},
              "sheet": {"title_field": "name"}},
             {"id": "names", "type": "text", "position": ["x", "y"], "text_field": "name"}]
            """
        let layers = try JSONDecoder().decode([MapLayer].self, from: Data(json.utf8)).map {
            MapLayerRows(layer: $0, rows: OneRow())
        }
        let targets = try drawing(layers, .light, nil).tapTargets
        #expect(targets.map(\.styleLayerID) == ["sites:clusters", "sites", "groups:clusters", "links"])
        #expect(targets.map(\.isCluster) == [true, false, true, false])
        #expect(targets.first?.source == layers[2])
    }

    private func drawing(
        _ layers: [MapLayerRows], _ palette: MapPalette, _ previous: MapDrawing?
    ) throws -> MapDrawing {
        try MapDrawing(layers: layers, palette: palette, tiles: nil, assets: "file:///map", previous: previous)
    }

    private func rows(_ id: String, _ rows: any MapRows = OneRow()) throws -> MapLayerRows {
        let layer = #"{"id": "\#(id)", "type": "scatterplot", "position": ["x", "y"], "fill_color": "brand"}"#
        return MapLayerRows(layer: try JSONDecoder().decode(MapLayer.self, from: Data(layer.utf8)), rows: rows)
    }
}

private struct OneRow: MapRows {
    let count = 1
    /// What the field "value" has.
    var other = 8.0

    func value(_ field: String, _ row: Int) -> JSONValue { .number(field == "value" ? other : 8) }
}

/// Reading it takes until the test lets it go on.
private final class SlowRow: MapRows {
    let count = 1
    private let state = Mutex((reads: 0, isHeld: true))

    var reads: Int { state.withLock { $0.reads } }

    func goOn() { state.withLock { $0.isHeld = false } }

    func value(_ field: String, _ row: Int) -> JSONValue {
        if field == "x" { state.withLock { $0.reads += 1 } }
        while state.withLock({ $0.isHeld }) { Thread.sleep(forTimeInterval: 0.001) }
        return .number(8)
    }
}

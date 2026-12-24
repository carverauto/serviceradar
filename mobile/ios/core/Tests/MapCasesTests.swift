import Foundation
import ServiceRadarCore
import Testing

/// The cases of mobile/map/tests, which the Kotlin core has to pass too.
struct MapCasesTests {
    private static let cases = Result { try read(SharedCases.self, "cases.json") }

    @Test func rowsBecomeFeatures() throws {
        for item in try Self.cases.get().features {
            let features = MapFeatures(layer: item.layer, rows: JSONRows(rows: item.rows), palette: palette(item.theme))
            let drawn = try JSONDecoder().decode(FeatureCollection.self, from: Data(features.geoJSON.utf8))
            let expected = item.features.map { [$0.properties, $0.coordinates] }
            let actual = drawn.features.map { [.object($0.properties), $0.geometry.coordinates] }
            #expect(expected.count == actual.count, "\(item.name)")
            for (expected, actual) in zip(expected, actual) {
                #expect(differences(.array(expected), .array(actual)) == [], "\(item.name)")
            }
            #expect(close(item.bounds, numbers(features.bounds)), "\(item.name)")
        }
    }

    @Test func layersThatCannotBeDrawnAreRefused() throws {
        let layers = try Self.cases.get().undrawable
        #expect(!layers.isEmpty)
        #expect(layers.allSatisfy { $0.isRefused })
    }

    @Test func numbersOutsideTheContractAreLimited() throws {
        for item in try Self.cases.get().limited {
            let styles = try [item.drawnAs, item.layer].map {
                let json = try MapStyle.json(layers: [$0], palette: .light, tiles: nil, assets: "file:///map")
                return try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
            }
            #expect(differences(styles[0], styles[1]) == [], "\(item.name)")
            guard let rows = item.rows else { continue }
            let features = try [item.drawnAs, item.layer].map {
                let json = MapFeatures(layer: $0, rows: JSONRows(rows: rows), palette: .light).geoJSON
                return try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
            }
            #expect(differences(features[0], features[1]) == [], "\(item.name)")
        }
    }

    @Test func arcsFollowTheSharedCurve() throws {
        for item in try Self.cases.get().arcs {
            let arc = linePoints(from: position(item.from), to: position(item.to), curved: true)
            #expect(arc.count == 25)
            for (index, expected) in item.points {
                let point = arc[try #require(Int(index))]
                #expect(close(expected, [point.longitude, point.latitude]), "\(item.from) \(item.to) \(index)")
            }
        }
    }

    @Test func theMapFitsItsData() throws {
        for item in try Self.cases.get().fit {
            let all = item.bounds.map { MapBounds(west: $0[0], south: $0[1], east: $0[2], north: $0[3]) }
            #expect(close(item.expected, numbers(MapBounds.around(all))), "\(item.bounds)")
        }
    }

    @Test func textOnAClusterStandsOut() throws {
        for item in try Self.cases.get().contrast {
            #expect(palette(item[0]).text(on: item[1]) == item[2])
        }
    }

    @Test func theStyleIsTheSharedOne() throws {
        let item = try read(StyleCase.self, "style.json")
        let json = try MapStyle.json(layers: item.layers, palette: palette(item.theme), tiles: nil, assets: item.assets)
        let style = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(differences(item.style, style) == [])
    }

    @Test func tilesAreBetweenTheOutlineAndTheLayers() throws {
        let item = try read(TilesCase.self, "tiles.json")
        let json = try MapStyle.json(layers: item.layers, palette: .light, tiles: item.tiles, assets: "file:///map")
        let style = try JSONDecoder().decode(DrawnStyle.self, from: Data(json.utf8))
        #expect(style.sources["map:tiles"] == item.source)
        #expect(style.layers.map { $0["id"] } == item.order.map(JSONValue.string))
        #expect(style.layers.map(JSONValue.object).contains(item.styleLayer))
    }
}

private struct SharedCases: Decodable {
    struct Features: Decodable {
        struct Feature: Decodable {
            let properties: JSONValue
            let coordinates: JSONValue
        }

        let name: String
        let theme: String
        let layer: MapLayer
        let rows: [[String: JSONValue]]
        let features: [Feature]
        let bounds: [Double]?
    }

    struct UndrawableLayer: Decodable {
        let isRefused: Bool

        init(from decoder: any Decoder) { isRefused = (try? MapLayer(from: decoder)) == nil }
    }

    struct Limited: Decodable {
        let name: String
        let layer: MapLayer
        let drawnAs: MapLayer
        let rows: [[String: JSONValue]]?

        private enum CodingKeys: String, CodingKey {
            case name, layer, rows
            case drawnAs = "drawn_as"
        }
    }

    struct Arc: Decodable {
        let from: [Double]
        let to: [Double]
        let points: [String: [Double]]
    }

    struct Fit: Decodable {
        let bounds: [[Double]]
        let expected: [Double]?
    }

    let features: [Features]
    let undrawable: [UndrawableLayer]
    let limited: [Limited]
    let arcs: [Arc]
    let fit: [Fit]
    let contrast: [[String]]
}

private struct StyleCase: Decodable {
    let layers: [MapLayer]
    let theme: String
    let assets: String
    let style: JSONValue
}

private struct TilesCase: Decodable {
    let tiles: String
    let layers: [MapLayer]
    let source: JSONValue
    let styleLayer: JSONValue
    let order: [String]

    private enum CodingKeys: String, CodingKey {
        case tiles, layers, source, order
        case styleLayer = "style_layer"
    }
}

private struct DrawnStyle: Decodable {
    let sources: [String: JSONValue]
    let layers: [[String: JSONValue]]
}

private struct FeatureCollection: Decodable {
    struct Feature: Decodable {
        let properties: [String: JSONValue]
        let geometry: Geometry
    }

    struct Geometry: Decodable {
        let coordinates: JSONValue
    }

    let features: [Feature]
}

private struct JSONRows: MapRows {
    let rows: [[String: JSONValue]]

    var count: Int { rows.count }

    func value(_ field: String, _ row: Int) -> JSONValue { rows[row][field] ?? .null }
}

private func read<Value: Decodable>(_ type: Value.Type, _ name: String) throws -> Value {
    try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: "map/tests/\(name)")))
}

private func palette(_ theme: String) -> MapPalette { theme == "dark" ? .dark : .light }

private func position(_ pair: [Double]) -> MapPosition { MapPosition(longitude: pair[0], latitude: pair[1]) }

private func numbers(_ bounds: MapBounds?) -> [Double]? {
    bounds.map { [$0.west, $0.south, $0.east, $0.north] }
}

private func close(_ expected: [Double]?, _ actual: [Double]?) -> Bool {
    guard let expected, let actual else { return expected == nil && actual == nil }
    return expected.count == actual.count && zip(expected, actual).allSatisfy { abs($0 - $1) < 2e-6 }
}

/// The paths where two values differ. Numbers may differ by rounding.
private func differences(_ expected: JSONValue, _ actual: JSONValue, _ path: String = "$") -> [String] {
    switch (expected, actual) {
    case (.object(let left), .object(let right)):
        return Set(left.keys).union(right.keys).sorted().flatMap { key -> [String] in
            guard let expected = left[key], let actual = right[key] else {
                return ["\(path).\(key): \(left[key] == nil ? "unexpected" : "missing")"]
            }
            return differences(expected, actual, "\(path).\(key)")
        }
    case (.array(let left), .array(let right)) where left.count == right.count:
        return zip(left, right).enumerated().flatMap { differences($1.0, $1.1, "\(path)[\($0)]") }
    default:
        if let left = expected.double, let right = actual.double, abs(left - right) < 2e-6 { return [] }
        return expected == actual ? [] : ["\(path): expected \(expected), got \(actual)"]
    }
}

extension JSONValue {
    fileprivate var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .number(let value): value
        default: nil
        }
    }
}

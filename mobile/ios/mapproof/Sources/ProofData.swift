import Foundation
import ServiceRadarCore

private let siteCount = 20_000

/// Public airports; the invented sites are scattered around them.
private let airports = [
    (-73.7789, 40.6398), (-122.375, 37.619), (-87.9048, 41.9786), (-46.4731, -23.4356), (4.7639, 52.3086),
    (8.5706, 50.0333), (28.2460, -26.1392), (55.3644, 25.2528), (77.1031, 28.5665), (103.9894, 1.3502),
    (140.3864, 35.7647), (151.1772, -33.9461),
]

/// The largest number of points a map layer may hold, once as points and once as labels, over lines and arcs.
func proofLayers(seed: UInt64) -> [MapLayerRows] {
    let sites = SiteRows(seed: seed)
    let layers: [MapLayer]
    do {
        layers = try JSONDecoder().decode([MapLayer].self, from: Data(layersJSON.utf8))
    } catch {
        // A proof without layers would measure nothing.
        preconditionFailure("the layers of the proof do not decode: \(error)")
    }
    return layers.map { layer in
        if case .lines = layer.kind {
            MapLayerRows(layer: layer, rows: RouteRows())
        } else {
            MapLayerRows(layer: layer, rows: sites)
        }
    }
}

private struct SiteRows: MapRows {
    private struct Site {
        let longitude: Double
        let latitude: Double
        let accessPoints: Int64
        let down: Int64
    }

    private let sites: [Site]

    init(seed: UInt64) {
        var random = SplitMix(state: seed)
        sites = (0..<siteCount).map { index in
            let (longitude, latitude) = airports[index % airports.count]
            // The sum of three uniform numbers is close enough to a bell curve.
            func scattered(_ width: Double) -> Double {
                (0..<3).reduce(0) { sum, _ in sum + Double.random(in: -width...width, using: &random) }
            }
            return Site(
                longitude: longitude + scattered(6), latitude: latitude + scattered(4),
                accessPoints: .random(in: 1...400, using: &random),
                down: Int.random(in: 0..<10, using: &random) == 0 ? .random(in: 1...3, using: &random) : 0)
        }
    }

    var count: Int { sites.count }

    func value(_ field: String, _ row: Int) -> JSONValue {
        let site = sites[row]
        return switch field {
        case "longitude": .number(site.longitude)
        case "latitude": .number(site.latitude)
        case "name": .string("SITE" + String(100_000 + row).dropFirst())
        case "status": .string(site.down > 0 ? "down" : "up")
        case "ap_count": .integer(site.accessPoints)
        case "down_count": .integer(site.down)
        default: .null
        }
    }
}

private struct RouteRows: MapRows {
    var count: Int { airports.count - 1 }

    func value(_ field: String, _ row: Int) -> JSONValue {
        switch field {
        case "from_longitude": .number(airports[row].0)
        case "from_latitude": .number(airports[row].1)
        case "to_longitude": .number(airports[row + 1].0)
        case "to_latitude": .number(airports[row + 1].1)
        case "name": .string("Route \(row)")
        default: .null
        }
    }
}

/// A random number generator with a seed, so that every phone draws the same map.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

/// Keep in step with ProofData.kt.
private let layersJSON = """
    [
      {"id": "lines", "sheet": {"title_field": "name"}, "type": "line", "color": "muted", "width": 1,
       "source_position": ["from_longitude", "from_latitude"], "target_position": ["to_longitude", "to_latitude"]},
      {"id": "arcs", "sheet": {"title_field": "name"}, "type": "arc", "color": "brand",
       "source_position": ["from_longitude", "from_latitude"], "target_position": ["to_longitude", "to_latitude"]},
      {"id": "sites", "sheet": {"title_field": "name"}, "type": "scatterplot", "position": ["longitude", "latitude"],
       "fill_color_field": "status", "fill_color_map": {"up": "ok", "down": "critical"},
       "radius_field": "ap_count",
       "cluster": {"aggregate_fields": ["ap_count", "down_count"]}},
      {"id": "names", "sheet": {"title_field": "name"}, "type": "text", "position": ["longitude", "latitude"],
       "text_field": "name", "min_zoom": 7}
    ]
    """

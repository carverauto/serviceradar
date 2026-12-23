/// The rows of one layer as GeoJSON for the layer's source in the style.
public struct MapFeatures: Sendable {
    /// The feature property that holds the row number, for a tap.
    public static let row = "row"

    static let color = "color"
    static let radius = "radius"
    static let text = "text"

    /// Field names are the author's, so sums get names that cannot collide with ours.
    static func sum(_ index: Int) -> String { "sum\(index)" }

    public let geoJSON: String
    /// Nil when no row has a position.
    public let bounds: MapBounds?

    /// Rows without a usable position are left out.
    public init(layer: MapLayer, rows: any MapRows, palette: MapPalette) {
        var features = FeatureWriter(rows: rows, palette: palette)
        switch layer.kind {
        case .points(let position, let fill, let radius, let cluster):
            features.points(position, fill, radius, sums: cluster?.sums ?? [])
        case .labels(let position, let textField, _, let color):
            features.labels(position, textField, color)
        case .lines(let source, let target, let curved, _, let color):
            features.lines(source, target, curved, color)
        }
        geoJSON = features.finished
        bounds = features.bounds
    }
}

/// Writes the text directly: a tree of JSON objects for 20,000 rows would take several times as long.
private struct FeatureWriter {
    private let rows: any MapRows
    private let palette: MapPalette
    private var out = #"{"type":"FeatureCollection","features":["#
    private(set) var bounds: MapBounds?

    init(rows: any MapRows, palette: MapPalette) {
        self.rows = rows
        self.palette = palette
    }

    var finished: String { out + "]}" }

    mutating func points(_ fields: PositionFields, _ fill: ColorRule, _ radius: RadiusRule, sums: [String]) {
        for row in 0..<rows.count {
            guard let position = position(fields, row) else { continue }
            start(row, fill)
            property(MapFeatures.radius)
            out += "\(radius.radius(radius.field.flatMap { rows.number($0, row) }))"
            for (index, field) in sums.enumerated() {
                property(MapFeatures.sum(index))
                out += "\(rows.number(field, row) ?? 0)"
            }
            point(position)
        }
    }

    mutating func labels(_ fields: PositionFields, _ textField: String, _ color: ColorRule) {
        for row in 0..<rows.count {
            guard let position = position(fields, row), let text = rows.text(textField, row), !text.isEmpty
            else { continue }
            start(row, color)
            property(MapFeatures.text)
            quoted(text)
            point(position)
        }
    }

    mutating func lines(_ source: PositionFields, _ target: PositionFields, _ curved: Bool, _ color: ColorRule) {
        for row in 0..<rows.count {
            guard let source = position(source, row), let target = position(target, row) else { continue }
            start(row, color)
            out += #"},"geometry":{"type":"LineString","coordinates":"#
            var separator = "["
            for point in linePoints(from: source, to: target, curved: curved) {
                out += separator
                coordinates(point)
                separator = ","
            }
            out += "]}}"
        }
    }

    private func position(_ fields: PositionFields, _ row: Int) -> MapPosition? {
        guard let longitude = rows.number(fields.longitude, row), let latitude = rows.number(fields.latitude, row),
            (-180...180).contains(longitude), (-90...90).contains(latitude)
        else { return nil }
        return MapPosition(longitude: longitude, latitude: latitude)
    }

    private mutating func start(_ row: Int, _ color: ColorRule) {
        if bounds != nil { out += "," }
        out += #"{"type":"Feature","properties":{""# + MapFeatures.row + "\":\(row)"
        property(MapFeatures.color)
        quoted(color.color(color.field.flatMap { rows.text($0, row) }, palette))
    }

    private mutating func property(_ name: String) { out += ",\"\(name)\":" }

    private mutating func point(_ position: MapPosition) {
        out += #"},"geometry":{"type":"Point","coordinates":"#
        coordinates(position)
        out += "}}"
    }

    private mutating func coordinates(_ position: MapPosition) {
        let (x, y) = (position.longitude, position.latitude)
        let old = bounds ?? MapBounds(west: x, south: y, east: x, north: y)
        bounds = MapBounds(
            west: min(old.west, x), south: min(old.south, y), east: max(old.east, x), north: max(old.north, y))
        out += "[\(x),\(y)]"
    }

    private mutating func quoted(_ text: String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"", "\\":
                out += "\\"
                out.unicodeScalars.append(scalar)
            case ..<" ":
                let code = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - code.count) + code
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }
}

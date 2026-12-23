/// The fields that hold a position.
public struct PositionFields: Decodable, Equatable, Sendable {
    public let longitude: String
    public let latitude: String

    public init(from decoder: any Decoder) throws {
        var fields = try decoder.unkeyedContainer()
        longitude = try fields.decode(String.self)
        latitude = try fields.decode(String.self)
        if !fields.isAtEnd {
            throw DecodingError.dataCorruptedError(in: fields, debugDescription: "more than two fields")
        }
    }
}

/// Which zoom levels show a layer; nil means no limit.
public struct ZoomRange: Equatable, Sendable {
    public let min: Double?
    public let max: Double?
}

public struct ClusterRule: Decodable, Equatable, Sendable {
    public let radius: Double
    /// From this zoom level on, every point is drawn by itself.
    public let disableAtZoom: Int
    public let sums: [String]
    public let fill: MapColor

    public init(from decoder: any Decoder) throws {
        let cluster = try decoder.container(keyedBy: LayerKey.self)
        radius = cluster.number("radius_pixels", within: 8...200) ?? 50
        disableAtZoom = Int(cluster.number("disable_at_zoom", within: 1...MapStyle.maxZoom) ?? 7)
        sums = cluster.optional("aggregate_fields") ?? []
        fill = cluster.optional("fill_color") ?? .named(.brand)
    }
}

/// A layer of a map panel, as the mobile API describes it.
///
/// Decoding fails when this app cannot draw the layer: an unknown type, an ID that is not made of letters, digits,
/// - and _, or a required key is missing.
public struct MapLayer: Decodable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case points(position: PositionFields, fill: ColorRule, radius: RadiusRule, cluster: ClusterRule?)
        case labels(position: PositionFields, textField: String, size: Double, color: ColorRule)
        case lines(source: PositionFields, target: PositionFields, curved: Bool, width: Double, color: ColorRule)
    }

    public let id: String
    public let zoom: ZoomRange
    public let kind: Kind
    /// Nil when the author names no details for a row.
    public let sheet: MapSheet?

    public init(from decoder: any Decoder) throws {
        let layer = try decoder.container(keyedBy: LayerKey.self)
        id = try layer.decode(String.self, forKey: "id")
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(Self.idCharacters.contains) else {
            throw DecodingError.dataCorruptedError(forKey: "id", in: layer, debugDescription: "not a layer ID")
        }
        let zooms = 0...MapStyle.maxZoom
        let low = layer.number("min_zoom", within: zooms)
        let high = layer.number("max_zoom", within: zooms)
        if let low, let high, low > high {
            zoom = ZoomRange(min: high, max: low)
        } else {
            zoom = ZoomRange(min: low, max: high)
        }
        sheet = layer.optional("sheet")
        let type = try layer.decode(String.self, forKey: "type")
        switch type {
        case "scatterplot":
            kind = .points(
                position: try layer.decode(PositionFields.self, forKey: "position"),
                fill: ColorRule(layer, "fill_color", fallback: .brand),
                radius: RadiusRule(layer),
                cluster: layer.optional("cluster"))
        case "text":
            kind = .labels(
                position: try layer.decode(PositionFields.self, forKey: "position"),
                textField: try layer.decode(String.self, forKey: "text_field"),
                size: layer.number("size", within: 8...32) ?? 12,
                color: ColorRule(layer, "color", fallback: .ink))
        case "line", "arc":
            kind = .lines(
                source: try layer.decode(PositionFields.self, forKey: "source_position"),
                target: try layer.decode(PositionFields.self, forKey: "target_position"),
                curved: type == "arc",
                width: layer.number("width", within: 1...16) ?? 2,
                color: ColorRule(layer, "color", fallback: .brand))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: "type", in: layer, debugDescription: "unknown layer type \(type)")
        }
    }

    private static let idCharacters = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".unicodeScalars)

    var cluster: ClusterRule? {
        if case .points(_, _, _, let cluster) = kind { cluster } else { nil }
    }

    /// The field whose value decides the colour of a row, if any.
    public var colorField: String? {
        switch kind {
        case .points(_, let color, _, _), .labels(_, _, _, let color), .lines(_, _, _, _, let color): color.field
        }
    }

    /// The field that a layer of labels writes on the map.
    public var textField: String? {
        if case .labels(_, let field, _, _) = kind { field } else { nil }
    }

    /// The style layer with the clusters of this layer, or nil when it has none.
    var clusterLayerID: String? { cluster == nil ? nil : "\(id):clusters" }
}

/// Any key: the names of the colour keys depend on the layer type.
struct LayerKey: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init(stringLiteral value: String) { stringValue = value }
    init?(intValue: Int) { nil }
}

extension KeyedDecodingContainer<LayerKey> {
    /// Nil when the key is missing or its value has another type.
    func optional<Value: Decodable>(_ key: String) -> Value? {
        try? decodeIfPresent(Value.self, forKey: LayerKey(stringValue: key))
    }

    /// The number in `key`, moved into `limits` as the server's rules for a mobile view allow it.
    func number(_ key: String, within limits: ClosedRange<Double>) -> Double? {
        guard let value: Double = optional(key), value.isFinite else { return nil }
        return max(limits.lowerBound, min(limits.upperBound, value))
    }
}

/// Lets the rest of a collection decode when one entry does not.
struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// A colour as a layer gives it: a name, or one value for each theme.
public enum MapColor: Decodable, Equatable, Sendable {
    case named(MapColorName)
    case themed(light: String, dark: String)

    private enum CodingKeys: String, CodingKey {
        case light, dark
    }

    public init(from decoder: any Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            guard let known = MapColorName(rawValue: name) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "unknown colour name"))
            }
            self = .named(known)
            return
        }
        let themes = try decoder.container(keyedBy: CodingKeys.self)
        func color(_ key: CodingKeys) throws -> String {
            let value = try themes.decode(String.self, forKey: key)
            guard value.isHexColor else {
                throw DecodingError.dataCorruptedError(forKey: key, in: themes, debugDescription: "not #rrggbb")
            }
            return value
        }
        self = .themed(light: try color(.light), dark: try color(.dark))
    }

    func value(_ palette: MapPalette) -> String {
        switch self {
        case .named(let name): palette[name]
        case .themed(let light, let dark): palette.isDark ? dark : light
        }
    }
}

/// One colour for every row, or a colour for each value of `field`.
public struct ColorRule: Equatable, Sendable {
    public let field: String?
    private let colors: [String: MapColor]
    private let defaultColor: MapColor

    /// Reads `key`, or `key_field`, `key_map` and `default_key`.
    init(_ layer: KeyedDecodingContainer<LayerKey>, _ key: String, fallback: MapColorName) {
        field = layer.optional("\(key)_field")
        if field == nil {
            colors = [:]
            defaultColor = layer.optional(key) ?? .named(fallback)
        } else {
            let map: [String: Lenient<MapColor>] = layer.optional("\(key)_map") ?? [:]
            colors = map.compactMapValues(\.value)
            defaultColor = layer.optional("default_\(key)") ?? .named(.unknown)
        }
    }

    /// `value` is the text of the row's `field`.
    public func color(_ value: String?, _ palette: MapPalette) -> String {
        (value.flatMap { colors[$0] } ?? defaultColor).value(palette)
    }
}

/// One radius for every row, or a radius computed from the number in `field`. In points.
public struct RadiusRule: Equatable, Sendable {
    public let field: String?
    private let fixed: Double
    private let minimum: Double
    private let maximum: Double
    private let scale: Double
    private let squareRoot: Bool

    init(_ layer: KeyedDecodingContainer<LayerKey>) {
        field = layer.optional("radius_field")
        fixed = layer.number("radius", within: Self.limits) ?? 5
        let low = layer.number("radius_min", within: Self.limits) ?? 5
        let high = layer.number("radius_max", within: Self.limits) ?? 24
        minimum = min(low, high)
        maximum = max(low, high)
        scale = layer.number("radius_scale", within: Self.scaleLimits) ?? 1
        squareRoot = layer.optional("radius_sqrt") ?? true
    }

    /// The radius of a point, in points, as the server's rules allow it.
    private static let limits = 1.0...64.0

    /// The factor from a row's number to a radius, as the server's rules allow it.
    private static let scaleLimits = 0.0...1_000_000.0

    public func radius(_ value: Double?) -> Double {
        guard field != nil else { return fixed }
        let number = value ?? 0
        let size = squareRoot ? max(number, 0).squareRoot() : number
        let radius = size * scale
        return radius.isNaN ? minimum : max(minimum, min(maximum, radius))
    }
}

extension String {
    /// `#rrggbb` with ASCII digits.
    var isHexColor: Bool {
        utf8.count == 7 && hasPrefix("#") && dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

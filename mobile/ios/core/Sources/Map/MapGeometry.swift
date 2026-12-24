import Foundation

/// Degrees. The end of a line across the antimeridian has a longitude beyond 180.
public struct MapPosition: Equatable, Sendable {
    public let longitude: Double
    public let latitude: Double

    public init(longitude: Double, latitude: Double) {
        self.longitude = longitude
        self.latitude = latitude
    }
}

/// Where a map starts when it is not fitted to its data.
public struct MapCamera: Decodable, Equatable, Sendable {
    public let longitude: Double
    public let latitude: Double
    public let zoom: Double

    public init(longitude: Double, latitude: Double, zoom: Double) {
        self.longitude = longitude
        self.latitude = latitude
        self.zoom = zoom
    }
}

public struct MapBounds: Equatable, Sendable {
    public let west: Double
    public let south: Double
    public let east: Double
    public let north: Double

    public init(west: Double, south: Double, east: Double, north: Double) {
        self.west = west
        self.south = south
        self.east = east
        self.north = north
    }

    /// About the size of a city, so that one site does not fill the map with an empty street corner.
    private static let smallestSpan = 0.1

    /// The area that shows everything, or nil when there is nothing to show.
    public static func around(_ all: [MapBounds]) -> MapBounds? {
        guard let first = all.first else { return nil }
        let west = all.reduce(first.west) { min($0, $1.west) }
        let south = all.reduce(first.south) { min($0, $1.south) }
        let east = all.reduce(first.east) { max($0, $1.east) }
        let north = all.reduce(first.north) { max($0, $1.north) }
        let sideways = max(0, smallestSpan - (east - west)) / 2
        let upwards = max(0, smallestSpan - (north - south)) / 2
        return MapBounds(
            west: west - sideways, south: max(-90, south - upwards), east: east + sideways,
            north: min(90, north + upwards))
    }
}

/// The points of a line or an arc from `source` to `target`, the short way around the world.
public func linePoints(from source: MapPosition, to target: MapPosition, curved: Bool) -> [MapPosition] {
    let difference = target.longitude - source.longitude
    let turn: Double = difference > 180 ? -360 : difference < -180 ? 360 : 0
    let end = MapPosition(longitude: target.longitude + turn, latitude: target.latitude)
    return curved ? arc(from: source, to: end) : [source, end]
}

private let arcSegments = 24

/// How far the control point is from the middle, as a part of the arc's length. The arc rises half as far.
private let arcBend = 0.4

/// A quadratic curve on the Web Mercator map that bends to the left of the way from `source` to `target`, so that
/// two arcs between the same places in opposite directions do not cover each other.
private func arc(from source: MapPosition, to target: MapPosition) -> [MapPosition] {
    let (x0, y0) = (source.longitude / 360, mercator(source.latitude))
    let (x1, y1) = (target.longitude / 360, mercator(target.latitude))
    let controlX = (x0 + x1) / 2 - arcBend * (y1 - y0)
    let controlY = (y0 + y1) / 2 + arcBend * (x1 - x0)
    return (0...arcSegments).map { step in
        let t = Double(step) / Double(arcSegments)
        let (a, b, c) = ((1 - t) * (1 - t), 2 * (1 - t) * t, t * t)
        return MapPosition(
            longitude: shortened((a * x0 + b * controlX + c * x1) * 360),
            latitude: shortened(latitude(a * y0 + b * controlY + c * y1)))
    }
}

/// The northernmost latitude of a square Web Mercator map.
private let mercatorEdge = 85.051129

private func mercator(_ latitude: Double) -> Double {
    let clamped = max(-mercatorEdge, min(mercatorEdge, latitude))
    return log(tan(.pi / 4 + clamped * .pi / 360)) / (2 * .pi)
}

private func latitude(_ y: Double) -> Double { atan(exp(y * 2 * .pi)) * 360 / .pi - 90 }

/// Six decimals are 0.1 m; more would only make 20,000 arcs slower to load.
private func shortened(_ degrees: Double) -> Double { (degrees * 1e6).rounded() / 1e6 }

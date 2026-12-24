/// A layer with the rows loaded for it so far.
///
/// Keep the instance while its rows stay the same: a new instance means new rows, which are drawn again.
public final class MapLayerRows: Sendable {
    public let layer: MapLayer
    public let rows: any MapRows

    public init(layer: MapLayer, rows: any MapRows) {
        self.layer = layer
        self.rows = rows
    }
}

extension MapLayerRows: Equatable {
    public static func == (left: MapLayerRows, right: MapLayerRows) -> Bool { left === right }
}

public final class DrawnLayer: Sendable {
    public let source: MapLayerRows
    public let features: MapFeatures

    init(source: MapLayerRows, features: MapFeatures) {
        self.source = source
        self.features = features
    }
}

/// Everything the map engine needs. Making one takes noticeable time, so do it away from the main thread.
public struct MapDrawing: Sendable {
    public let style: String
    public let layers: [DrawnLayer]
    /// The area that shows all rows, or nil when there are none.
    public let bounds: MapBounds?
    private let palette: MapPalette

    /// Takes the layers that have not changed from `previous`. `tiles` is the address of a background map, if any.
    public init(
        layers: [MapLayerRows], palette: MapPalette, tiles: String?, assets: String, previous: MapDrawing?
    ) throws {
        let reusable = previous.map { $0.palette == palette ? $0.layers : [] } ?? []
        self.layers = layers.map { source in
            reusable.first { $0.source === source }
                ?? DrawnLayer(
                    source: source, features: MapFeatures(layer: source.layer, rows: source.rows, palette: palette))
        }
        style = try MapStyle.json(layers: layers.map(\.layer), palette: palette, tiles: tiles, assets: assets)
        bounds = MapBounds.around(self.layers.compactMap(\.features.bounds))
        self.palette = palette
    }
}

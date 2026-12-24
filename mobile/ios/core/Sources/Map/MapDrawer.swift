/// Makes the drawings of one map, one after the other and away from the main thread.
///
/// The layers of a map arrive one by one, and each asks for a new drawing. A drawing that nobody waits for any more is
/// finished all the same, so without a turn several would fill the memory with the same layers.
public actor MapDrawer {
    private var last: MapDrawing?

    public init() {}

    /// Takes over the layers that have not changed since the drawing before. Throws when the calling task was cancelled
    /// before its turn.
    public func draw(
        layers: [MapLayerRows], palette: MapPalette, tiles: String?, assets: String
    ) throws -> MapDrawing {
        try Task.checkCancellation()
        let next = try MapDrawing(layers: layers, palette: palette, tiles: tiles, assets: assets, previous: last)
        last = next
        return next
    }
}

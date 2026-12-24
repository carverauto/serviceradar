import ServiceRadarCore
import SwiftUI

/// Draws the layers of a map panel over the bundled country outline, or over `tiles` when there is an address.
///
/// The map starts at `camera`, or shows all rows when that is nil, until the user moves it. A tap on a cluster zooms
/// in; a tap on a row of a layer that has a sheet calls `onTap` with the layer and the number of the row.
public struct LayerMap: View {
    private let layers: [MapLayerRows]
    private let camera: MapCamera?
    private let palette: MapPalette
    private let tiles: String?
    private let onTap: (MapLayerRows, Int) -> Void

    @State private var drawer = MapDrawer()
    @State private var drawing: MapDrawing?

    public init(
        layers: [MapLayerRows], camera: MapCamera?, palette: MapPalette, tiles: String?,
        onTap: @escaping (MapLayerRows, Int) -> Void
    ) {
        self.layers = layers
        self.camera = camera
        self.palette = palette
        self.tiles = tiles
        self.onTap = onTap
    }

    public var body: some View {
        EngineView(drawing: drawing, camera: camera, onTap: onTap)
            .task(id: Input(layers: layers, palette: palette, tiles: tiles)) { await draw() }
    }

    private func draw() async {
        let next = try? await drawer.draw(layers: layers, palette: palette, tiles: tiles, assets: mapAssets)
        if !Task.isCancelled, let next { drawing = next }
    }
}

/// What a drawing is made from: a new drawing is made when this changes.
private struct Input: Equatable {
    let layers: [MapLayerRows]
    let palette: MapPalette
    let tiles: String?
}

/// The files of mobile/map in the app.
private let mapAssets = Bundle.main.bundleURL.appending(path: "map", directoryHint: .notDirectory).absoluteString

private struct EngineView: UIViewRepresentable {
    let drawing: MapDrawing?
    let camera: MapCamera?
    let onTap: (MapLayerRows, Int) -> Void

    func makeCoordinator() -> MapEngine { MapEngine() }

    func makeUIView(context: Context) -> UIView { context.coordinator.view }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.onTap = onTap
        if let drawing { context.coordinator.show(drawing, camera: camera) }
    }

    static func dismantleUIView(_ view: UIView, coordinator: MapEngine) { coordinator.stop() }
}

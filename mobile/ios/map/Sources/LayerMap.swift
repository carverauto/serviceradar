import ServiceRadarCore
import SwiftUI

/// Draws the layers of a map panel over the bundled country outline.
///
/// The map starts at `camera`, or shows all rows when that is nil, until the user moves it. A tap on a cluster zooms
/// in; a tap on anything else calls `onTap` with the layer and the number of its row.
public struct LayerMap: View {
    private let layers: [MapLayerRows]
    private let camera: MapCamera?
    private let palette: MapPalette
    private let onTap: (MapLayerRows, Int) -> Void

    @State private var drawing: MapDrawing?

    public init(
        layers: [MapLayerRows], camera: MapCamera?, palette: MapPalette,
        onTap: @escaping (MapLayerRows, Int) -> Void
    ) {
        self.layers = layers
        self.camera = camera
        self.palette = palette
        self.onTap = onTap
    }

    public var body: some View {
        EngineView(drawing: drawing, camera: camera, onTap: onTap)
            .task(id: Input(layers: layers.map(ObjectIdentifier.init), palette: palette)) { await draw() }
    }

    private func draw() async {
        let (layers, palette, previous) = (layers, palette, drawing)
        let next = await Task.detached {
            try? MapDrawing(layers: layers, palette: palette, assets: mapAssets, previous: previous)
        }.value
        if !Task.isCancelled, let next { drawing = next }
    }
}

/// What a drawing is made from: a new drawing is made when this changes.
private struct Input: Equatable {
    let layers: [ObjectIdentifier]
    let palette: MapPalette
}

/// The files of mobile/map in the app.
private let mapAssets = Bundle.main.bundleURL.appending(path: "map").absoluteString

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
}

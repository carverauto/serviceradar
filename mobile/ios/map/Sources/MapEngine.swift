import MapLibre
import ServiceRadarCore
import UIKit

/// Brings a MapLibre map to the state of the latest `MapDrawing`.
@MainActor
final class MapEngine: NSObject {
    /// Without a style of its own, a new map loads one from maplibre.org.
    let view = MLNMapView(frame: .zero, styleJSON: #"{"version": 8, "sources": {}, "layers": []}"#)
    var onTap: (MapLayerRows, Int) -> Void = { _, _ in }

    private var drawing: MapDrawing?
    private var camera: MapCamera?

    private var requestedStyle: String?
    private var style: MLNStyle?
    /// What each source of `style` contains, or will contain once it is parsed.
    private var sent: [String: DrawnLayer] = [:]
    /// What each source of `style` shows. Taps are resolved against its rows.
    private var rendered: [String: DrawnLayer] = [:]
    /// The layers still to be parsed, in order. One worker fills the sources one after the other: a parsed layer of
    /// 20,000 rows takes many times the memory of its text.
    private var pending: [DrawnLayer] = []
    private var filling: Task<Void, Never>?

    private var place: Place?
    private var movedByUser = false

    /// Where the map was last moved to.
    private enum Place: Equatable {
        case camera(MapCamera)
        case bounds(MapBounds)
    }

    override init() {
        super.init()
        view.delegate = self
        view.maximumZoomLevel = MapStyle.maxZoom
        view.isRotateEnabled = false
        view.isPitchEnabled = false
        view.showsCompassView = false
        view.showsLogoView = false
        view.showsAttributionButton = false

        // One finger scrolls the page around the map. Without this, nobody gets past a map that fills the screen.
        for case let pan as UIPanGestureRecognizer in view.gestureRecognizers ?? [] {
            pan.maximumNumberOfTouches = 2
            pan.minimumNumberOfTouches = 2
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        // The map has its own tap gestures, such as a double tap to zoom. They come first.
        for case let other as UITapGestureRecognizer in view.gestureRecognizers ?? [] { tap.require(toFail: other) }
        view.addGestureRecognizer(tap)
    }

    func show(_ drawing: MapDrawing, camera: MapCamera?) {
        self.drawing = drawing
        self.camera = camera
        update()
    }

    private func update() {
        guard let drawing else { return }
        move(drawing)
        if drawing.style != requestedStyle {
            requestedStyle = drawing.style
            style = nil
            sent = [:]
            rendered = [:]
            pending = []
            view.styleJSON = drawing.style
        }
        guard style != nil else { return }
        let changed = drawing.layers.filter { sent[$0.source.layer.id] !== $0 }
        guard !changed.isEmpty else { return }
        for layer in changed { sent[layer.source.layer.id] = layer }
        pending = pending.filter { sent[$0.source.layer.id] === $0 } + changed
        if filling == nil { filling = Task { await fillPending() } }
    }

    private func fillPending() async {
        while !Task.isCancelled, !pending.isEmpty { await fill(pending.removeFirst()) }
        if !Task.isCancelled { filling = nil }
    }

    /// The map left the screen: nothing more is parsed or shown.
    func stop() {
        view.delegate = nil
        onTap = { _, _ in }
        filling?.cancel()
        filling = nil
        pending = []
        drawing = nil
        camera = nil
        requestedStyle = nil
        style = nil
        sent = [:]
        rendered = [:]
    }

    /// Parses the rows away from the main thread, and drops them when newer ones have arrived meanwhile.
    private func fill(_ layer: DrawnLayer) async {
        let id = layer.source.layer.id
        guard !Task.isCancelled, sent[id] === layer, rendered[id] !== layer else { return }
        let parsed = await Task.detached { ParsedShape(layer.features.geoJSON) }.value
        guard !Task.isCancelled, sent[id] === layer, let source = style?.source(withIdentifier: id) as? MLNShapeSource
        else { return }
        source.shape = parsed.shape
        rendered[id] = layer
    }

    private func move(_ drawing: MapDrawing) {
        guard !movedByUser, let next = camera.map(Place.camera) ?? drawing.bounds.map(Place.bounds), next != place
        else { return }
        // Fitting bounds needs a map larger than the space around them.
        if case .bounds = next, view.bounds.width <= 2 * fitPadding || view.bounds.height <= 2 * fitPadding { return }
        place = next
        switch next {
        case .camera(let camera):
            view.setCenter(
                CLLocationCoordinate2D(latitude: camera.latitude, longitude: camera.longitude), zoomLevel: camera.zoom,
                animated: false)
        case .bounds(let bounds):
            let area = MLNCoordinateBounds(
                sw: CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.west),
                ne: CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.east))
            let padding = UIEdgeInsets(top: fitPadding, left: fitPadding, bottom: fitPadding, right: fitPadding)
            view.setVisibleCoordinateBounds(area, edgePadding: padding, animated: false, completionHandler: nil)
        }
    }

    /// Tries exactly the tapped spot first, then the area of a finger; in both, the uppermost layer wins.
    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        let spot = recognizer.location(in: view)
        let targets = drawing?.tapTargets ?? []
        for radius in [1.0, 22.0] {
            let area = CGRect(x: spot.x - radius, y: spot.y - radius, width: 2 * radius, height: 2 * radius)
            for target in targets where hit(target, area) { return }
        }
    }

    private func hit(_ target: TapTarget, _ area: CGRect) -> Bool {
        let source = target.source
        let feature = view.visibleFeatures(in: area, styleLayerIdentifiers: [target.styleLayerID]).first
        if target.isCluster {
            guard let cluster = feature as? MLNPointFeatureCluster else { return false }
            zoom(into: cluster, of: source.layer.id)
            return true
        }
        // For a moment after new rows arrived, the map still shows the ones before them.
        guard let feature, let shown = rendered[source.layer.id]?.source,
            let row = (feature.attribute(forKey: MapFeatures.row) as? NSNumber)?.intValue
        else { return false }
        if (0..<shown.rows.count).contains(row) { onTap(shown, row) }
        return true
    }

    private func zoom(into cluster: MLNPointFeatureCluster, of sourceID: String) {
        guard let source = style?.source(withIdentifier: sourceID) as? MLNShapeSource else { return }
        let zoom = source.zoomLevel(forExpanding: cluster)
        guard zoom >= 0 else { return }
        movedByUser = true
        view.setCenter(cluster.coordinate, zoomLevel: zoom, animated: true)
    }
}

// MapLibre calls its delegate on the main thread, but its Objective-C protocol does not say so.
extension MapEngine: MLNMapViewDelegate {
    /// A style that was replaced before it finished loading lacks the sources of the requested one, and is ignored.
    nonisolated func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
        MainActor.assumeIsolated {
            guard requestedStyle != nil, let drawing, let style = view.style,
                drawing.layers.allSatisfy({ style.source(withIdentifier: $0.source.layer.id) is MLNShapeSource })
            else { return }
            self.style = style
            sent = [:]
            rendered = [:]
            pending = []
            update()
        }
    }

    nonisolated func mapView(
        _ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool
    ) {
        let gestures: MLNCameraChangeReason = [
            .gesturePan, .gesturePinch, .gestureZoomIn, .gestureZoomOut, .gestureOneFingerZoom,
        ]
        if reason.isDisjoint(with: gestures) { return }
        MainActor.assumeIsolated { movedByUser = true }
    }

    /// A map shown before it had a size could not fit its rows yet.
    nonisolated func mapViewDidFinishRenderingFrame(_ mapView: MLNMapView, fullyRendered: Bool) {
        MainActor.assumeIsolated {
            if place == nil, let drawing { move(drawing) }
        }
    }
}

private let fitPadding: CGFloat = 32

/// A shape that one task makes and hands over to the main thread.
private struct ParsedShape: @unchecked Sendable {
    let shape: MLNShape?

    init(_ geoJSON: String) {
        shape = try? MLNShape(data: Data(geoJSON.utf8), encoding: String.Encoding.utf8.rawValue)
    }
}

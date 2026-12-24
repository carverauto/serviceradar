import Foundation

/// A MapLibre style that draws layers over the country outline.
///
/// Each layer has a source and a style layer with its own ID. The sources start empty and are filled with
/// `MapFeatures`. The names of everything else contain a colon, which layer IDs cannot.
public enum MapStyle {
    /// The closest zoom level the map allows.
    public static let maxZoom = 22.0

    /// The style as JSON. `assets` is the address of the bundled files of mobile/map, and `tiles` that of a background
    /// map with 256 pixels for each tile, as in `https://tiles.example.com/{z}/{x}/{y}.png`. The outline stays below
    /// the tiles, for when they cannot be loaded.
    public static func json(layers: [MapLayer], palette: MapPalette, tiles: String?, assets: String) throws -> String {
        var sources: [String: Any] = [
            "map:countries": ["type": "geojson", "data": "\(assets)/countries.geojson"]
        ]
        var background = outline(palette)
        if let tiles {
            sources["map:tiles"] = ["type": "raster", "tiles": [tiles], "tileSize": 256] as [String: Any]
            background.append(["id": "map:tiles", "type": "raster", "source": "map:tiles"])
        }
        for layer in layers { sources[layer.id] = source(layer) }
        let style: [String: Any] = [
            "version": 8,
            "glyphs": "\(assets)/glyphs/{fontstack}/{range}.pbf",
            "sources": sources,
            "layers": background + layers.flatMap { styleLayers($0, palette) },
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: style), as: UTF8.self)
    }

    private static func outline(_ palette: MapPalette) -> [[String: Any]] {
        [
            ["id": "map:sea", "type": "background", "paint": ["background-color": palette.subtle]],
            [
                "id": "map:land", "type": "fill", "source": "map:countries",
                "paint": ["fill-color": palette.surface],
            ],
            [
                "id": "map:borders", "type": "line", "source": "map:countries",
                "paint": ["line-color": palette.outline, "line-width": 0.5] as [String: Any],
            ],
        ]
    }

    private static func source(_ layer: MapLayer) -> [String: Any] {
        var source: [String: Any] = [
            "type": "geojson",
            "data": ["type": "FeatureCollection", "features": [Any]()] as [String: Any],
        ]
        guard let cluster = layer.cluster else { return source }
        source["cluster"] = true
        source["clusterRadius"] = cluster.radius
        source["clusterMaxZoom"] = cluster.disableAtZoom - 1
        // A source is not divided further than this, so clusters could not split beyond it.
        source["maxzoom"] = max(18, cluster.disableAtZoom)
        var sums: [String: Any] = [:]
        for index in cluster.sums.indices {
            sums[MapFeatures.sum(index)] = ["+", get(MapFeatures.sum(index))] as [Any]
        }
        source["clusterProperties"] = sums
        return source
    }

    private static func styleLayers(_ layer: MapLayer, _ palette: MapPalette) -> [[String: Any]] {
        switch layer.kind {
        case .points(_, _, _, let cluster):
            var points = styleLayer(layer, layer.id, "circle")
            points["paint"] =
                [
                    "circle-radius": get(MapFeatures.radius),
                    "circle-color": get(MapFeatures.color),
                ].merging(rim(palette)) { $1 }
            guard let cluster else { return [points] }
            points["filter"] = ["!", isCluster] as [Any]
            return [points] + clusterLayers(layer, cluster, palette)

        case .labels(_, _, let size, _):
            var labels = styleLayer(layer, layer.id, "symbol")
            labels["layout"] = text(get(MapFeatures.text), size: size).merging([
                "text-anchor": "bottom",
                // In units of the text size. Leaves room for a point at the same place.
                "text-offset": [0, -16 / size],
            ]) { $1 }
            labels["paint"] = textPaint(get(MapFeatures.color), palette)
            return [labels]

        case .lines(_, _, _, let width, _):
            var lines = styleLayer(layer, layer.id, "line")
            lines["layout"] = ["line-cap": "round", "line-join": "round"]
            lines["paint"] = ["line-color": get(MapFeatures.color), "line-width": width] as [String: Any]
            return [lines]
        }
    }

    /// The circle, the number of points inside it and the sums below it.
    private static func clusterLayers(
        _ layer: MapLayer, _ cluster: ClusterRule, _ palette: MapPalette
    ) -> [[String: Any]] {
        let fill = cluster.fill.value(palette)
        var circle = styleLayer(layer, "\(layer.id):clusters", "circle")
        circle["filter"] = isCluster
        circle["paint"] = ["circle-radius": bySize(16, 20, 26), "circle-color": fill].merging(rim(palette)) { $1 }

        var count = styleLayer(layer, "\(layer.id):counts", "symbol")
        count["filter"] = isCluster
        count["layout"] = text(get("point_count_abbreviated"), size: 12).merging(alwaysShown) { $1 }
        count["paint"] = ["text-color": palette.text(on: fill)]
        if cluster.sums.isEmpty { return [circle, count] }

        var lines: [Any] = ["concat"]
        for (index, field) in cluster.sums.enumerated() {
            lines.append((index == 0 ? "" : "\n") + field.replacingOccurrences(of: "_", with: " ") + " ")
            lines.append(["number-format", get(MapFeatures.sum(index)), ["max-fraction-digits": 1]] as [Any])
        }
        var sums = styleLayer(layer, "\(layer.id):sums", "symbol")
        sums["filter"] = isCluster
        // They give way to the names and sums around them. A closer look shows them.
        sums["layout"] = text(lines, size: 10).merging([
            "text-anchor": "top",
            "text-offset": bySize(below(16), below(20), below(26)),
        ]) { $1 }
        sums["paint"] = textPaint(palette.ink, palette)
        return [circle, count, sums]
    }

    private static func styleLayer(_ layer: MapLayer, _ id: String, _ type: String) -> [String: Any] {
        var result: [String: Any] = ["id": id, "type": type, "source": layer.id]
        if let min = layer.zoom.min { result["minzoom"] = min }
        // MapLibre hides a layer at its maxzoom, the contract only beyond it. That matters where the map ends.
        if let max = layer.zoom.max, max < maxZoom { result["maxzoom"] = max }
        return result
    }

    private static let isCluster = ["has", "point_count"]

    private static var alwaysShown: [String: Any] { ["text-allow-overlap": true, "text-ignore-placement": true] }

    private static func get(_ property: String) -> [String] { ["get", property] }

    private static func bySize(_ small: Any, _ medium: Any, _ large: Any) -> [Any] {
        ["step", get("point_count"), small, 100, medium, 1000, large]
    }

    /// Below a circle with this radius, in units of the text size, which is 10.
    private static func below(_ radius: Double) -> [Any] { ["literal", [0, (radius + 2) / 10]] }

    private static func rim(_ palette: MapPalette) -> [String: Any] {
        ["circle-stroke-width": 1, "circle-stroke-color": palette.surface]
    }

    private static func text(_ content: Any, size: Double) -> [String: Any] {
        ["text-field": content, "text-font": ["NotoSans-Regular"], "text-size": size]
    }

    private static func textPaint(_ color: Any, _ palette: MapPalette) -> [String: Any] {
        ["text-color": color, "text-halo-color": palette.surface, "text-halo-width": 1.5]
    }
}

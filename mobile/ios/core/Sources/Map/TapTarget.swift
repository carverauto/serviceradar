/// A style layer that does something when the user taps it: a cluster opens up, a row shows its details.
public struct TapTarget: Equatable, Sendable {
    public let source: MapLayerRows
    public let styleLayerID: String
    public let isCluster: Bool
}

extension MapDrawing {
    /// What a tap can hit, the uppermost first. A layer without details, such as names over sites, is no obstacle.
    public var tapTargets: [TapTarget] {
        layers.reversed().map(\.source).flatMap { source in
            var targets: [TapTarget] = []
            if let id = source.layer.clusterLayerID {
                targets.append(TapTarget(source: source, styleLayerID: id, isCluster: true))
            }
            if source.layer.sheet != nil {
                targets.append(TapTarget(source: source, styleLayerID: source.layer.id, isCluster: false))
            }
            return targets
        }
    }
}

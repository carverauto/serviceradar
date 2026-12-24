import Foundation
import ServiceRadarCore

/// What a map panel draws. The rows of each layer are loaded separately.
public struct MapData: Decodable, Equatable, Sendable {
    public enum Layer: Equatable, Sendable {
        case drawable(MapLayer)
        /// A layer that is newer than this app.
        case unsupported(id: String, type: String)
    }

    /// The most layers that a map shows.
    public static let maximumLayers = 6

    /// Where the map starts. Nil shows all rows.
    public let camera: MapCamera?
    /// The first one is below the others. At most `maximumLayers`, the first of each ID.
    public let layers: [Layer]
    /// The layers after the first `maximumLayers`, which the map does not show.
    public let omittedLayers: Int

    private enum CodingKeys: CodingKey { case fit, view, layers }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fit = try container.decode(Bool.self, forKey: .fit)
        let view = fit ? nil : try container.decodeIfPresent(MapCamera.self, forKey: .view)
        // A place that is not on the map shows all rows.
        camera = view.flatMap { $0.isOnMap ? $0 : nil }
        var ids: Set<String> = []
        let listed = try container.decode(LenientList<Layer>.self, forKey: .layers).wrappedValue
            .filter { ids.insert($0.id).inserted }
        layers = Array(listed.prefix(Self.maximumLayers))
        omittedLayers = listed.count - layers.count
    }

    var drawable: [MapLayer] {
        layers.compactMap { if case .drawable(let layer) = $0 { layer } else { nil } }
    }
}

extension MapData.Layer {
    public var id: String {
        switch self {
        case .drawable(let layer): layer.id
        case .unsupported(let id, _): id
        }
    }
}

extension MapCamera {
    fileprivate var isOnMap: Bool {
        (-180...180).contains(longitude) && (-90...90).contains(latitude) && (0...MapStyle.maxZoom).contains(zoom)
    }
}

extension MapData.Layer: Decodable {
    private enum CodingKeys: CodingKey { case id, type }

    public init(from decoder: any Decoder) throws {
        // Read again without the rules for the names of other documents: a layer has names an author chose.
        let json = try JSONEncoder().encode(JSONValue(from: decoder))
        if let layer = try? JSONDecoder().decode(MapLayer.self, from: json) {
            self = .drawable(layer)
        } else {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self = .unsupported(
                id: try container.decode(String.self, forKey: .id),
                type: try container.decode(String.self, forKey: .type))
        }
    }
}

/// The answer for one layer: its rows, or why its query failed.
public enum LayerResult: Sendable {
    /// `unplaced` is how many rows the server left out because they have no position.
    case rows(ArrowTable, isTruncated: Bool, unplaced: Int)
    case error(PanelError)

    static let mediaType = "application/vnd.apache.arrow.file"
    /// The client handles these, whatever the body says.
    private static let notRefusals: Set = [401, 404, 429, 503]

    private struct Refusal: ServerDocument {
        let error: PanelError
    }

    init(_ response: HTTPResponse) throws(APIError) {
        // A proxy can answer with the same status and no reason.
        if response.status != 200, !Self.notRefusals.contains(response.status),
            let refusal = try? Refusal(document: response.body)
        {
            self = .error(refusal.error)
            return
        }
        let file = try response.successBody()
        guard let table = try? ArrowTable(file: file) else { throw .unexpected(status: nil) }
        self = .rows(
            table, isTruncated: response.header("x-serviceradar-truncated") == "true",
            unplaced: max(response.header("x-serviceradar-unplaced").flatMap(Int.init) ?? 0, 0))
    }
}

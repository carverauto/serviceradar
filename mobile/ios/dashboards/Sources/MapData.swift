import Foundation
import ServiceRadarCore

/// What a map panel draws. The rows of each layer are loaded separately.
public struct MapData: Decodable, Equatable, Sendable {
    public enum Layer: Equatable, Sendable {
        case drawable(MapLayer)
        /// A layer that is newer than this app.
        case unsupported(id: String, type: String)
    }

    /// Where the map starts. Nil shows all rows.
    public let camera: MapCamera?
    /// The first one is below the others.
    public let layers: [Layer]

    private enum CodingKeys: CodingKey { case fit, view, layers }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fit = try container.decode(Bool.self, forKey: .fit)
        camera = fit ? nil : try container.decodeIfPresent(MapCamera.self, forKey: .view)
        layers = try container.decode(LenientList<Layer>.self, forKey: .layers).wrappedValue
    }

    var drawable: [MapLayer] {
        layers.compactMap { if case .drawable(let layer) = $0 { layer } else { nil } }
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

    private struct Refusal: ServerDocument {
        let error: PanelError
    }

    init(_ response: HTTPResponse) throws(APIError) {
        // A proxy can answer with the same status and no reason.
        if response.status != 200, let refusal = try? Refusal(document: response.body) {
            self = .error(refusal.error)
            return
        }
        let file = try response.successBody()
        guard let table = try? ArrowTable(file: file) else { throw .unexpected(status: nil) }
        self = .rows(
            table, isTruncated: response.header("x-serviceradar-truncated") == "true",
            unplaced: response.header("x-serviceradar-unplaced").flatMap(Int.init) ?? 0)
    }
}

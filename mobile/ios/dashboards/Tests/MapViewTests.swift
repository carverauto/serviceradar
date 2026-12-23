import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// What the user reads about a map. The cases of mobile/map/tests/panel.json are Android's too.
@Suite struct MapViewTests {
    private static let cases = Result {
        try JSONDecoder().decode(
            SharedCases.self, from: Data(contentsOf: URL(fileURLWithPath: "map/tests/panel.json")))
    }

    @Test func aMapSaysWhatIsMissing() throws {
        for item in try Self.cases.get().panels {
            let view = try panelView(try state(item.data, item.answers))
            guard case .map(let map) = view.body else { return #expect(Bool(false), "\(item.name)") }
            #expect(map.description == item.description, "\(item.name)")
            if let titles = item.listed { #expect(map.listed.map(\.title) == titles, "\(item.name)") }
            #expect(view.notes == item.notes, "\(item.name)")
            #expect(view.canRetry == item.canRetry, "\(item.name)")
        }
    }

    @Test func aMapWithOnlyNewerLayersOpensInTheBrowser() throws {
        let item = try Self.cases.get().onlyNewerLayers
        #expect(try panelView(state(item.data, [:])).body == .unsupported(item.message))
    }

    @Test func aRowHasATitleDetailsAndALink() throws {
        for item in try Self.cases.get().rows {
            let layer = try mapLayer(item.layer, OneRow(fields: item.row))
            let row = layer.row(0)
            #expect(row.title == item.title && row.detail == item.detail, "\(item.name)")
            #expect(row.fields.map { [$0.label, $0.value] } == item.fields, "\(item.name)")
            #expect(layer.link(0) == item.link?.link && layer.link(0)?.label == item.link?.label, "\(item.name)")
        }
    }

    @Test func aTimeIsThatOfTheDevice() throws {
        let layer = """
            {"id":"sites","type":"scatterplot","position":["x","y"],"sheet":{"fields":["last_seen"]}}
            """
        let rows = OneRow(fields: ["last_seen": .string("2026-05-04T10:20:30Z")])
        let row = try mapLayer(JSONDecoder().decode(JSONValue.self, from: Data(layer.utf8)), rows).row(0)
        #expect(row.fields.first?.value.contains("12:20") == true)
    }

    /// The panel was loaded at 12:20 in Berlin.
    @Test func rowsThatCouldNotBeRenewedStayWithTheirTime() throws {
        let item = try #require(try Self.cases.get().panels.first)
        var state = try state(item.data, item.answers)
        state.layers["sites"]?.finish(.failure(.offline), at: .distantFuture)
        let view = try panelView(state)
        #expect(view.notes == ["Data from 12:20. Not reachable."] && view.canRetry)
        guard case .map(let map) = view.body else { return #expect(Bool(false)) }
        #expect(map.layers.map(\.count) == [1])
    }

    @Test func aTapOnRowsThatWereJustRenewedOpensTheTappedOnes() throws {
        let item = try #require(try Self.cases.get().panels.first)
        var state = try state(item.data, item.answers)
        guard case .map(let before) = try panelView(state).body else { return #expect(Bool(false)) }
        let tapped = try #require(before.layers.first).drawn
        state.layers["sites"]?.finish(try #require(item.answers["sites"]).result(), at: .distantFuture)
        guard case .map(let map) = try panelView(state).body else { return #expect(Bool(false)) }
        #expect(map.layers.first?.drawn !== tapped)
        #expect(map.layer(tapped)?.drawn === tapped)
    }

    private func state(
        _ data: JSONValue, _ answers: [String: SharedCases.Answer]
    ) throws -> OpenDashboard.PanelState {
        let result = try panelResult(String(decoding: JSONEncoder().encode(data), as: UTF8.self))
        guard case .map(let map)? = result.data else { throw CancellationError() }
        var layers: [String: OpenDashboard.LayerState] = [:]
        for case .drawable(let layer) in map.layers {
            var state = OpenDashboard.LayerState(layer)
            if let answer = answers[layer.id] { state.finish(try answer.result(), at: result.generatedAt) }
            layers[layer.id] = state
        }
        return .init(result: result, layers: layers)
    }

    private func mapLayer(_ layer: JSONValue, _ rows: OneRow) throws -> MapView.Layer {
        let json = String(decoding: try JSONEncoder().encode(layer), as: UTF8.self)
        let result = try panelResult(#"{"kind":"map","fit":true,"view":null,"layers":[\#(json)]}"#)
        guard case .map(let map)? = result.data, case .drawable(let layer)? = map.layers.first else {
            throw CancellationError()
        }
        return MapView.Layer(drawn: MapLayerRows(layer: layer, rows: rows), formats: berlin)
    }
}

private struct OneRow: MapRows {
    let fields: [String: JSONValue]
    let count = 1

    func value(_ field: String, _ row: Int) -> JSONValue { fields[field] ?? .null }
}

private struct SharedCases: Decodable {
    struct Answer: Decodable {
        let count: Int?
        let truncated: Bool?
        let unplaced: Int?
        let error: PanelError?

        func result() throws -> Result<LayerResult, APIError> {
            if let error { return .success(.error(error)) }
            guard let count else { return .failure(.offline) }
            let rows = Array(repeating: Double?.some(1), count: count)
            let table = try ArrowTable(file: ArrowWriter(.init("longitude", numbers: rows)).file())
            return .success(.rows(table, isTruncated: truncated ?? false, unplaced: unplaced ?? 0))
        }
    }

    struct Panel: Decodable {
        let name: String
        let data: JSONValue
        let answers: [String: Answer]
        let description: String
        let listed: [String]?
        let notes: [String]
        let canRetry: Bool

        private enum CodingKeys: String, CodingKey {
            case name, data, answers, description, listed, notes
            case canRetry = "can_retry"
        }
    }

    struct Newer: Decodable {
        let data: JSONValue
        let message: String
    }

    struct Row: Decodable {
        let name: String
        let layer: JSONValue
        let row: [String: JSONValue]
        let title: String
        let detail: String?
        let fields: [[String]]
        let link: Link?
    }

    struct Link: Decodable {
        let label: String
        let link: MapLink

        private enum CodingKeys: String, CodingKey { case label, type, id }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            label = try container.decode(String.self, forKey: .label)
            let id = try container.decode(String.self, forKey: .id)
            switch try container.decode(String.self, forKey: .type) {
            case "device": link = .device(id: id)
            case "alert": link = .alert(id: id)
            default: link = .dashboard(try container.decode(DashboardType.self, forKey: .type), id: id)
            }
        }
    }

    let panels: [Panel]
    let onlyNewerLayers: Newer
    let rows: [Row]

    private enum CodingKeys: String, CodingKey {
        case panels, rows
        case onlyNewerLayers = "only_newer_layers"
    }
}

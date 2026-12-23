import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// Answers that break the rules of the server. The app shows what it safely can, and never fails because of them.
@Suite struct ServerLimitsTests {
    private func dashboard(_ change: (inout [String: Any]) -> Void) throws -> Dashboard {
        var document = try #require(
            try JSONSerialization.jsonObject(with: example("dashboard_package")) as? [String: Any])
        change(&document)
        return try Dashboard(document: JSONSerialization.data(withJSONObject: document))
    }

    private func basemap(_ light: String?, _ dark: String?, _ attribution: String?) throws -> Basemap? {
        try dashboard { document in
            let fields = ["light_url": light, "dark_url": dark, "attribution": attribution]
            document["basemap"] = fields.compactMapValues(\.self)
        }.basemap
    }

    private func map(_ data: String) throws -> MapData {
        guard case .map(let map)? = try panelResult(data).data else { throw CancellationError() }
        return map
    }

    @Test func aBasemapIsAnHTTPSAddressWithAnAttribution() throws {
        let good = "https://tiles.example.com/{z}/{x}/{y}.png"
        #expect(try basemap(good, good, "Example Maps") != nil)
        let unsafe = [
            "http://tiles.example.com/{z}/{x}/{y}.png", "file:///data/{z}/{x}/{y}.png", "asset://tiles/{z}/{x}/{y}.png",
            "mbtiles:///tiles.mbtiles", "https://user:secret@tiles.example.com/{z}/{x}/{y}.png",
            "https:///{z}/{x}/{y}.png", "",
        ]
        for address in unsafe {
            #expect(try basemap(address, good, "Example Maps") == nil, "\(address)")
            #expect(try basemap(good, address, "Example Maps") == nil, "\(address)")
        }
        #expect(try basemap(good, good, " ") == nil)
        // The dashboard still opens, with the app's own outline.
        #expect(try basemap(good, nil, "Example Maps") == nil)
    }

    @Test func panelsCountOnceAndRefreshAtMostDaily() throws {
        let twice = try dashboard { document in
            var panels = document["panels"] as? [[String: Any]] ?? []
            panels[0]["refresh_seconds"] = Int(Int32.max)
            document["panels"] = panels + panels
        }
        #expect(twice.panels.map(\.id) == ["map-1", "stat-1"])
        #expect(twice.panels.first?.refreshSeconds == 86_400)
    }

    @Test func aVariableCountsOnce() throws {
        let region: [String: Any] = [
            "name": "region", "label": "Region", "type": "string", "options": ["north", "south"], "default": "north",
        ]
        var again = region
        again["label"] = "Region again"
        let once = try dashboard { $0["variables"] = [region] }
        let twice = try dashboard { $0["variables"] = [region, again] }
        #expect(twice.variables.map(\.label) == ["Region"])
        #expect(twice.hasSameContent(as: once))
    }

    @Test func aMapStartsOnlyAtAPlaceOnTheMap() throws {
        func camera(_ view: String) throws -> MapCamera? {
            try map(#"{"kind":"map","fit":false,"view":\#(view),"layers":[]}"#).camera
        }
        let start = MapCamera(longitude: 10.5, latitude: 50, zoom: 4)
        #expect(try camera(#"{"longitude":10.5,"latitude":50,"zoom":4}"#) == start)
        for view in [
            #"{"longitude":10.5,"latitude":95,"zoom":4}"#, #"{"longitude":190,"latitude":50,"zoom":4}"#,
            #"{"longitude":10.5,"latitude":50,"zoom":-1}"#, #"{"longitude":10.5,"latitude":50,"zoom":40}"#,
        ] {
            #expect(try camera(view) == nil, "\(view)")
        }
    }

    @Test func anAvailabilityCanBeAPartOfAWhole() throws {
        let data = """
            {"kind":"availability","ratio":0.994,"available":99.4,"total":100,"text":"99.4%","label":null,
             "severity":null}
            """
        guard case .figure(let figure) = try panelBody(data) else { return #expect(Bool(false)) }
        #expect(figure.detail == "99.4 of 100")
    }

    @Test func aMapIsNotEmptyBeforeItsLayersAreAsked() throws {
        let data = """
            {"kind":"map","fit":true,"view":null,
             "layers":[{"id":"sites","type":"scatterplot","position":["longitude","latitude"]}]}
            """
        #expect(try panelView(.init(result: panelResult(data))).notes == [])
    }

    @Test func aPageAfterThisOneComesAfterIt() throws {
        for next in [0, -1] {
            let folder = """
                {"folder":null,"breadcrumbs":[],"folders":[],"dashboards":[],"templates":[],"favorites":[],
                 "next_page":\(next)}
                """
            #expect(try FolderPage(document: Data(folder.utf8)).next == nil)
            let search = #"{"folders":[],"dashboards":[],"next_page":\#(next)}"#
            #expect(try SearchPage(document: Data(search.utf8)).next == nil)
        }
        #expect(try SearchPage(document: Data(#"{"folders":[],"dashboards":[],"next_page":2}"#.utf8)).next == 2)
    }

    @MainActor @Test func aLayerAnswerThatTheClientHandlesIsNoReason() async throws {
        let dashboard = try Dashboard(document: example("dashboard_package"))
        let inputs = OpenDashboard(dashboard, api: DashboardsAPI(client: try signedInClient(StubTransport(404)))).inputs
        func layer(_ transport: StubTransport) async throws -> LayerResult {
            try await DashboardsAPI(client: signedInClient(transport))
                .layer("sites", of: "map-1", in: dashboard, inputs: inputs)
        }
        let reason = Data(#"{"error":{"code":"query_failed","message":"Why"}}"#.utf8)
        await #expect(throws: APIError.notFound) { try await layer(StubTransport(404, body: reason)) }
        await #expect(throws: APIError.serverUnavailable(retryAfter: nil)) {
            try await layer(StubTransport(429, body: reason))
        }
        await #expect(throws: APIError.serverUnavailable(retryAfter: nil)) {
            try await layer(StubTransport(503, body: reason))
        }
        let file = ArrowWriter(.init("ap_count", integers: [4])).file()
        let answer = StubTransport(200, headers: ["x-serviceradar-unplaced": "-2"], body: file)
        guard case .rows(_, _, let unplaced) = try await layer(answer) else { return #expect(Bool(false)) }
        #expect(unplaced == 0)
    }
}

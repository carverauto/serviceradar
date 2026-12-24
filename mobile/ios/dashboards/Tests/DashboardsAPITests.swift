import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@Suite struct DashboardsAPITests {
    private static let root = "https://host01.example.com/api/mobile/v1/dashboards"

    private func api(_ transport: StubTransport) throws -> DashboardsAPI {
        DashboardsAPI(client: try signedInClient(transport))
    }

    @Test func readsAFolder() async throws {
        let transport = StubTransport(200, body: try example("dashboards_folder"))
        let page = try await api(transport).folder("f-1", page: 2)
        #expect(page == (try FolderPage(document: example("dashboards_folder"))))
        _ = try await api(transport).folder(nil)
        #expect(await transport.requests.map(\.method) == [.get, .get])
        #expect(
            await transport.requests.map(\.url.absoluteString) == [
                Self.root + "?folder=f-1&page=2", Self.root + "?page=0",
            ])
    }

    @Test func searches() async throws {
        let transport = StubTransport(200, body: try example("dashboards_search"))
        _ = try await api(transport).search("B12 & up", page: 1)
        #expect(await transport.requests.map(\.url.absoluteString) == [Self.root + "/search?page=1&q=B12%20%26%20up"])
    }

    @Test func opensADashboardAtItsFolder() async throws {
        let transport = StubTransport(200, body: try example("dashboard"))
        _ = try await api(transport).dashboard("d-1", folder: "f-1")
        _ = try await api(transport).dashboard("d-1", folder: nil)
        #expect(
            await transport.requests.map(\.url.absoluteString) == [
                Self.root + "/authored/d-1?folder=f-1", Self.root + "/authored/d-1",
            ])
    }

    @Test func aPackageHasPlacesOfItsOwn() async throws {
        let transport = StubTransport(200, body: try example("dashboard_package"))
        let api = try api(transport)
        let dashboard = try await api.dashboard("example-package", type: .package, folder: nil)
        let inputs = try await inputs(dashboard)
        _ = try? await api.panel("map-1", of: dashboard, inputs: inputs)
        _ = try? await api.layer("sites", of: "map-1", in: dashboard, inputs: inputs)
        let requests = await transport.requests
        let package = Self.root + "/package/example-package"
        #expect(
            requests.map(\.url.absoluteString) == [
                package, package + "/panels/map-1/data", package + "/panels/map-1/layers/sites/data",
            ])
        #expect(try body(of: requests[2]) == body(of: requests[1]))
        #expect(requests[2].maximumResponseBytes == 32 * 1024 * 1024)
    }

    @Test func aLayerHasRowsOrAReason() async throws {
        let dashboard = try Dashboard(document: example("dashboard_package"))
        func layer(_ transport: StubTransport) async throws -> LayerResult {
            try await api(transport).layer(
                "sites", of: "map-1", in: dashboard, inputs: try await inputs(dashboard))
        }
        let file = ArrowWriter(.init("ap_count", integers: [4, nil])).file()
        let headers = ["X-ServiceRadar-Truncated": "true", "x-serviceradar-unplaced": "3"]
        guard case .rows(let rows, true, 3) = try await layer(StubTransport(200, headers: headers, body: file)) else {
            return #expect(Bool(false))
        }
        #expect(rows.count == 2 && rows.value("ap_count", 0) == .integer(4) && rows.value("ap_count", 1) == .null)
        guard case .rows(_, false, 0) = try await layer(StubTransport(200, body: file)) else {
            return #expect(Bool(false))
        }

        for (status, code) in [(403, PanelError.Code.forbidden), (409, .starrocksRequired), (502, .queryFailed)] {
            let body = Data(#"{"error":{"code":"\#(code.rawValue)","message":"Why"}}"#.utf8)
            guard case .error(let error) = try await layer(StubTransport(status, body: body)) else {
                return #expect(Bool(false))
            }
            #expect(error.code == code && error.message == "Why")
        }
        for (transport, error) in [
            (StubTransport(502, body: Data("<html>".utf8)), APIError.serverUnavailable(retryAfter: nil)),
            (StubTransport(404), .notFound), (StubTransport(200, body: Data("{}".utf8)), .unexpected(status: nil)),
        ] {
            await #expect(throws: error) { try await layer(transport) }
        }
    }

    @Test func returnsTheFavoriteTheServerStored() async throws {
        let transport = StubTransport(200, body: Data(#"{"favorite":false}"#.utf8))
        #expect(try await api(transport).setFavorite(true, .package, id: "example-package") == false)
        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString == Self.root + "/favorite")
        #expect(
            try body(of: request)
                == .object(["type": .string("package"), "id": .string("example-package"), "favorite": .bool(true)]))
    }

    @Test(arguments: ["", ".", "../../v2", "a/b", "a?b", "a%2Fb", "\u{E9}"])
    func anIDCannotLeadToAnotherPath(id: String) async throws {
        let transport = StubTransport(200, body: try example("dashboard"))
        let api = try api(transport)
        await #expect(throws: APIError.notFound) { try await api.dashboard(id, folder: nil) }
        #expect(await transport.requests.isEmpty)
    }

    @Test func runsAnSRQLQuery() async throws {
        let transport = StubTransport(200, body: try example("srql"))
        let result = try await SRQLAPI(client: signedInClient(transport)).query("in:devices", limit: 2, cursor: "c-1")
        #expect(result.rows.count == 2)
        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString == "https://host01.example.com/api/query")
        #expect(
            try body(of: request)
                == .object(["query": .string("in:devices"), "limit": .integer(2), "cursor": .string("c-1")]))
    }
}

/// What the dashboard starts with.
@MainActor private func inputs(_ dashboard: Dashboard) throws -> PanelInputs {
    OpenDashboard(dashboard, api: DashboardsAPI(client: try signedInClient(StubTransport(404)))).inputs
}

func body(of request: HTTPRequest) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
}

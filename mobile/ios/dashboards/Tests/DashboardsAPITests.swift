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

func body(of request: HTTPRequest) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
}

import Foundation
import ServiceRadarCore
import Testing

@Suite struct APIClientTests {
    private func client(_ transport: StubTransport, store: MemoryStore = MemoryStore()) throws -> APIClient {
        try signedInClient(transport, store: store)
    }

    @Test func readsBootstrapAndKeepsWhatItDoesNotKnow() async throws {
        let transport = StubTransport(
            200,
            body: Data(
                """
                {"api_level":1,"added_later":true,
                 "user":{"id":"u-1","display_name":"Test User","login_count":9007199254740993},
                 "permissions":["devices.view","added.later"],
                 "features":[{"id":"flows","available":false,"reason":"starrocks_required"},
                             {"id":"added_later","available":true,"reason":null,"extra":1}],
                 "home_dashboard":null}
                """.utf8))
        let bootstrap = try await client(transport).bootstrap()

        #expect(
            bootstrap.user
                == .object([
                    "id": .string("u-1"), "display_name": .string("Test User"),
                    "login_count": .integer(9_007_199_254_740_993),
                ]))
        #expect(bootstrap.permissions == ["devices.view", "added.later"])
        #expect(bootstrap.features.map(\.id) == ["flows", "added_later"])
        #expect(bootstrap.features.map(\.reason) == ["starrocks_required", nil])
        #expect(bootstrap.homeDashboard == nil)
        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString == "https://host01.example.com/api/mobile/v1/bootstrap")
        #expect(request.headers["Authorization"] == "Bearer access-1")
    }

    @Test func skipsMalformedListEntries() async throws {
        let transport = StubTransport(
            200,
            body: Data(
                """
                {"api_level":1,"user":{},"permissions":["devices.view",7,null,{"id":"x"}],
                 "features":[{"id":"flows","available":true,"reason":null},{"available":true},"text",null],
                 "home_dashboard":null}
                """.utf8))
        let bootstrap = try await client(transport).bootstrap()
        #expect(bootstrap.permissions == ["devices.view"])
        #expect(bootstrap.features.map(\.id) == ["flows"])
    }

    @Test(arguments: [
        (StubTransport(failing: .offline), APIError.offline),
        (StubTransport(failing: .untrustedCertificate), .untrustedCertificate),
        (StubTransport(failing: .failed), .unexpected(status: nil)),
        (
            StubTransport(400, body: Data(#"{"error":"starrocks_required"}"#.utf8)),
            .rejected(reason: "starrocks_required")
        ),
        (StubTransport(400, body: Data("<html>".utf8)), .rejected(reason: nil)),
        (StubTransport(403), .forbidden),
        (StubTransport(404), .notFound),
        (StubTransport(429, headers: ["retry-after": "12"]), .serverUnavailable(retryAfter: 12)),
        (StubTransport(503, headers: ["Retry-After": "86400"]), .serverUnavailable(retryAfter: 3600)),
        (StubTransport(503, headers: ["Retry-After": "soon"]), .serverUnavailable(retryAfter: nil)),
        (StubTransport(500), .serverUnavailable(retryAfter: nil)),
        (StubTransport(520), .serverUnavailable(retryAfter: nil)),
        (StubTransport(failing: .cancelled), .cancelled),
        (StubTransport(200, body: Data("[]".utf8)), .unexpected(status: nil)),
        (StubTransport(200, body: Data(#"{"api_level":1}"#.utf8)), .unexpected(status: nil)),
        // The installation was updated after sign-in, and the rest may look different.
        (StubTransport(200, body: Data(#"{"api_level":2}"#.utf8)), .incompatible(.appTooOld)),
        // The token must not follow a redirect to another host.
        (StubTransport(302, headers: ["Location": "https://host02.example.com/"]), .unexpected(status: 302)),
        (StubTransport(200, body: Data(count: 8 * 1024 * 1024 + 1)), .unexpected(status: 200)),
    ])
    func namesTheFailure(transport: StubTransport, error: APIError) async throws {
        let client = try client(transport)
        await #expect(throws: error) { try await client.bootstrap() }
        #expect(await transport.requests.count == 1)
    }

    @Test func aQueryKeepsItsText() async throws {
        let transport = StubTransport(200)
        _ = try await client(transport).get("/api/devices", query: ["q": "Gate 12 & \u{E9}+1#", "page": "2"])
        let url = "https://host01.example.com/api/devices?page=2&q=Gate%2012%20%26%20%C3%A9%2B1%23"
        #expect(await transport.requests.map(\.url.absoluteString) == [url])
    }

    @Test func aPostIsSentAgainWithANewToken() async throws {
        let app = try await SignedInFixture()
        let transport = RecordingTransport(server: app.server)
        let client = APIClient(address: host01, transport: transport, session: app.session)
        await app.server.rejectAccessTokens()
        _ = try await client.post("/api/query", json: ["query": "in:devices"])

        let posts = await transport.requests.filter { $0.url.path == "/api/query" }
        #expect(posts.map(\.method) == [.post, .post])
        #expect(posts.map(\.body) == Array(repeating: Data(#"{"query":"in:devices"}"#.utf8), count: 2))
        #expect(posts.map(\.headers["Content-Type"]) == ["application/json", "application/json"])
        #expect(posts.map(\.headers["Authorization"]) == ["Bearer access-1", "Bearer access-2"])
    }

    @Test func retriesOnceWhenANewTokenIsRefusedToo() async throws {
        let app = try await SignedInFixture()
        let refusing = RefusingAPI()
        let client = APIClient(address: host01, transport: refusing, session: app.session)
        await #expect(throws: APIError.unexpected(status: 401)) { try await client.bootstrap() }
        #expect(await refusing.requests == 2)
        #expect(await app.server.refreshRequests == 1)
        #expect(app.store.tokens?.accessToken == "access-2")
    }

    @Test func aFileIsNoAnswerWhenANewTokenIsRefusedToo() async throws {
        let app = try await SignedInFixture()
        let refusing = RefusingAPI()
        let client = APIClient(address: host01, transport: refusing, session: app.session)
        await #expect(throws: APIError.unexpected(status: 401)) {
            try await client.postForFile("/api/file", json: ["a": 1], type: "text/plain", maximumBytes: 1024)
        }
        #expect(await refusing.requests == 2)
    }

    @Test func secretsStayOutOfPrintedValues() async throws {
        let transport = StubTransport(200, body: Data("private-body".utf8))
        let store = MemoryStore()
        _ = try? await client(transport, store: store).bootstrap()
        let request = try #require(await transport.requests.first)
        let response = try await transport.send(request)
        let tokens = try #require(store.tokens)
        for value in [request, response, tokens, [tokens]] as [Any] {
            for text in [String(describing: value), String(reflecting: value)] {
                #expect(!text.contains("access-1") && !text.contains("refresh-1") && !text.contains("private-body"))
            }
        }
    }
}

/// Notes what is sent to a server.
private actor RecordingTransport: HTTPTransport {
    private(set) var requests: [HTTPRequest] = []
    private let server: FakeServer

    init(server: FakeServer) { self.server = server }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        requests.append(request)
        return try await server.send(request)
    }
}

/// Answers 401 to every API request.
private actor RefusingAPI: HTTPTransport {
    private(set) var requests = 0

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        requests += 1
        return HTTPResponse(status: 401)
    }
}

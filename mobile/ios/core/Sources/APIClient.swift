import Foundation

/// Authenticated requests to one installation.
public struct APIClient: Sendable {
    static let maximumResponseBytes = 8 * 1024 * 1024

    private let address: InstallationAddress
    private let transport: any HTTPTransport
    private let session: Session

    public init(address: InstallationAddress, transport: any HTTPTransport, session: Session) {
        self.address = address
        self.transport = transport
        self.session = session
    }

    public func bootstrap() async throws(APIError) -> Bootstrap {
        try Bootstrap(document: await get("/api/mobile/v1/bootstrap"))
    }

    /// The body at a path.
    public func get(_ path: String, query: [String: String] = [:]) async throws(APIError) -> Data {
        try await answer(.get, path, query: query)
    }

    /// The body of the answer to a JSON body.
    public func post(_ path: String, json: some Encodable) async throws(APIError) -> Data {
        guard let body = try? JSONEncoder().encode(json) else { throw .unexpected(status: nil) }
        return try await answer(.post, path, body: body)
    }

    /// A token the server refuses is replaced once. With a 401 the server did nothing yet, so
    /// a POST can be sent again too.
    private func answer(
        _ method: HTTPRequest.Method, _ path: String, query: [String: String] = [:], body: Data? = nil
    ) async throws(APIError) -> Data {
        guard let url = address.url(path: path, query: query) else { throw .unexpected(status: nil) }

        let token = try await session.accessToken()
        var response = try await send(method, url, body, token: token.value)
        if response.status == 401 {
            response = try await send(method, url, body, token: session.accessToken(replacing: token).value)
        }
        if response.status == 400 {
            throw .rejected(reason: (try? JSONDecoder().decode(Refusal.self, from: response.body))?.error)
        }
        return try response.successBody()
    }

    private struct Refusal: Decodable {
        let error: String
    }

    private func send(
        _ method: HTTPRequest.Method, _ url: URL, _ body: Data?, token: String
    ) async throws(APIError) -> HTTPResponse {
        var headers = ["Accept": "application/json", "Authorization": "Bearer \(token)"]
        if body != nil { headers["Content-Type"] = "application/json" }
        return try await transport.response(
            to: HTTPRequest(
                method: method, url: url, headers: headers, body: body,
                maximumResponseBytes: Self.maximumResponseBytes))
    }
}

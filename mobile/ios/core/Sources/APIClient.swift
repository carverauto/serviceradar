import Foundation

/// Authenticated requests to one installation.
public struct APIClient: Sendable {
    static let maximumResponseBytes = 8 * 1024 * 1024
    private static let json = "application/json"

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

    /// The body of the answer to a JSON body. `isRead` says that the request changes nothing on the server.
    public func post(_ path: String, json: some Encodable, isRead: Bool = false) async throws(APIError) -> Data {
        guard let body = try? JSONEncoder().encode(json) else { throw .unexpected(status: nil) }
        return try await answer(.post, path, body: body, isRead: isRead)
    }

    /// The answer to a JSON body, whatever its status apart from 401. For a file of the media type `type`, whose
    /// headers count and whose request can fail with a reason of its own. The request only reads.
    public func postForFile(
        _ path: String, json: some Encodable, type: String, maximumBytes: Int
    ) async throws(APIError) -> HTTPResponse {
        guard let body = try? JSONEncoder().encode(json) else { throw .unexpected(status: nil) }
        let response = try await response(
            .post, path, body: body, type: type, maximumBytes: maximumBytes, isRead: true)
        // The server refused the new token too.
        if response.status == 401 { throw .unexpected(status: 401) }
        return response
    }

    private func answer(
        _ method: HTTPRequest.Method, _ path: String, query: [String: String] = [:], body: Data? = nil,
        isRead: Bool = false
    ) async throws(APIError) -> Data {
        let response = try await response(
            method, path, query: query, body: body, type: Self.json, maximumBytes: Self.maximumResponseBytes,
            isRead: isRead)
        if response.status == 400 {
            throw .rejected(reason: (try? JSONDecoder().decode(Refusal.self, from: response.body))?.error)
        }
        return try response.successBody()
    }

    private struct Refusal: Decodable {
        let error: String
    }

    /// A token the server refuses is replaced once. With a 401 the server did nothing yet, so
    /// a POST can be sent again too.
    private func response(
        _ method: HTTPRequest.Method, _ path: String, query: [String: String] = [:], body: Data?, type: String,
        maximumBytes: Int, isRead: Bool
    ) async throws(APIError) -> HTTPResponse {
        guard let url = address.url(path: path, query: query) else { throw .unexpected(status: nil) }

        func send(_ token: String) async throws(APIError) -> HTTPResponse {
            // A failed request for a file is answered with JSON.
            let accepted = type == Self.json ? type : "\(type), \(Self.json)"
            var headers = ["Accept": accepted, "Authorization": "Bearer \(token)"]
            if body != nil { headers["Content-Type"] = Self.json }
            return try await transport.response(
                to: HTTPRequest(
                    method: method, url: url, headers: headers, body: body, maximumResponseBytes: maximumBytes,
                    isRead: isRead))
        }

        let token = try await session.accessToken()
        let response = try await send(token.value)
        guard response.status == 401 else { return response }
        return try await send(session.accessToken(replacing: token).value)
    }
}

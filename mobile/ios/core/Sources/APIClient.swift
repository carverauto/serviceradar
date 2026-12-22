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

    /// The body at a path. A token the server refuses is replaced once.
    func get(_ path: String) async throws(APIError) -> Data {
        guard let url = address.url(path: path) else { throw .unexpected(status: nil) }

        let token = try await session.accessToken()
        var response = try await send(url, token: token)
        if response.status == 401 {
            response = try await send(url, token: session.accessToken(replacing: token))
        }
        return try response.successBody()
    }

    private func send(_ url: URL, token: String) async throws(APIError) -> HTTPResponse {
        try await transport.response(
            to: HTTPRequest(
                method: .get, url: url,
                headers: ["Accept": "application/json", "Authorization": "Bearer \(token)"],
                body: nil, maximumResponseBytes: Self.maximumResponseBytes))
    }
}

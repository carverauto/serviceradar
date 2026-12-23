import Foundation

/// The token and revocation requests of one installation.
struct OAuthClient: Sendable {
    let endpoints: OAuthEndpoints
    let transport: any HTTPTransport
    let now: @Sendable () -> Date

    func exchange(_ code: AuthorizationCode) async throws(APIError) -> TokenPair {
        try await tokens([
            "grant_type": "authorization_code",
            "code": code.code,
            "redirect_uri": OAuthEndpoints.redirectURI,
            "client_id": endpoints.clientID,
            "code_verifier": code.verifier,
        ])
    }

    /// Without a new refresh token in the answer, the old one stays in use.
    func refresh(_ refreshToken: String) async throws(APIError) -> TokenPair {
        let pair = try await tokens([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": endpoints.clientID,
        ])
        return TokenPair(
            accessToken: pair.accessToken, refreshToken: pair.refreshToken ?? refreshToken, expiresAt: pair.expiresAt)
    }

    /// Any token of the session ends it on the server. A failure is not reported:
    /// the caller has already dropped the tokens.
    func revoke(_ token: String) async {
        _ = try? await post(endpoints.revocationURL, ["token": token, "client_id": endpoints.clientID])
    }

    private func tokens(_ fields: KeyValuePairs<String, String>) async throws(APIError) -> TokenPair {
        // Counted from before the request, so a slow answer never makes a token look fresher.
        let requestedAt = now()
        let response = try await post(endpoints.tokenURL, fields)

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if response.status == 400,
            (try? decoder.decode(Failure.self, from: response.body))?.error == "invalid_grant"
        {
            throw .sessionEnded
        }
        let body = try response.successBody()
        guard let success = try? decoder.decode(Success.self, from: body),
            success.tokenType.lowercased() == "bearer", success.expiresIn > 0, Self.isHeaderSafe(success.accessToken)
        else { throw .unexpected(status: response.status) }
        return TokenPair(
            accessToken: success.accessToken,
            // An empty token cannot be used, so it counts as none.
            refreshToken: success.refreshToken.flatMap { $0.isEmpty ? nil : $0 },
            expiresAt: requestedAt + success.expiresIn)
    }

    private func post(
        _ url: URL, _ fields: KeyValuePairs<String, String>
    ) async throws(APIError) -> HTTPResponse {
        try await transport.response(
            to: HTTPRequest(
                method: .post, url: url,
                headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"],
                body: Data(FormEncoding.encode(fields).utf8), maximumResponseBytes: 64 * 1024))
    }

    private static func isHeaderSafe(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    private struct Success: Decodable {
        let accessToken: String
        let tokenType: String
        let expiresIn: Double
        let refreshToken: String?
    }

    private struct Failure: Decodable {
        let error: String
    }
}

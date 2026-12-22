import Foundation

public enum DiscoveryError: Error, Equatable {
    /// The address did not answer with a valid ServiceRadar discovery document.
    case notServiceRadar
    case incompatible(APILevelMismatch)
    /// No answer to judge: the installation is offline, busy or not trusted, or the caller was cancelled.
    case unreachable(APIError)
}

/// What an installation says about itself before sign-in.
public struct Discovery: Equatable, Sendable {
    static let path = "/.well-known/serviceradar/mobile"

    public enum SignIn: Equatable, Sendable {
        case available(OAuthEndpoints)
        case unavailable(UnavailableReason)
    }

    public enum UnavailableReason: Equatable, Sendable {
        /// A gateway in front of the installation signs users in and blocks app requests.
        case passiveProxy
        case other
    }

    public let apiLevel: Int
    public let signIn: SignIn

    public init(document: Data, address: InstallationAddress) throws(DiscoveryError) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        guard let header = try? decoder.decode(Header.self, from: document), header.product == "serviceradar" else {
            throw .notServiceRadar
        }
        // Checked before the rest, whose shape may differ at another level.
        if let mismatch = APILevelMismatch(level: header.apiLevel) { throw .incompatible(mismatch) }
        apiLevel = header.apiLevel

        guard let body = try? decoder.decode(Body.self, from: document),
            let endpoints = OAuthEndpoints(body.oauth, address: address)
        else { throw .notServiceRadar }
        if body.signIn.available {
            signIn = .available(endpoints)
        } else {
            signIn = .unavailable(body.signIn.reason == "passive_proxy" ? .passiveProxy : .other)
        }
    }

    public static func fetch(
        from address: InstallationAddress, using transport: any HTTPTransport
    ) async throws(DiscoveryError) -> Discovery {
        guard let url = address.url(path: path) else { throw .notServiceRadar }
        // Room for the page of another web server, so that it is read and seen for what it is.
        let request = HTTPRequest(
            method: .get, url: url, headers: ["Accept": "application/json"], body: nil,
            maximumResponseBytes: 1024 * 1024)
        let body: Data
        do {
            body = try await transport.response(to: request).successBody()
        } catch {
            switch error {
            case .offline, .untrustedCertificate, .cancelled, .serverUnavailable, .unexpected(status: nil):
                throw DiscoveryError.unreachable(error)
            default: throw DiscoveryError.notServiceRadar
            }
        }
        return try Discovery(document: body, address: address)
    }

    private struct Header: Decodable {
        let product: String
        let apiLevel: Int
    }

    private struct Body: Decodable {
        struct SignIn: Decodable {
            let available: Bool
            let reason: String?
        }
        let signIn: SignIn
        let oauth: OAuthEndpoints.Document
    }
}

/// How to sign in to one installation. Every URL is on the installation's own origin.
public struct OAuthEndpoints: Equatable, Sendable {
    /// The only redirect this app is registered for with the system.
    public static let redirectURI = "com.serviceradar.mobile:/oauth/callback"

    public let clientID: String
    public let scope: String
    public let authorizationURL: URL
    public let tokenURL: URL
    public let revocationURL: URL

    struct Document: Decodable {
        let clientId: String
        let scope: String
        let redirectUri: String
        let authorizationPath: String
        let tokenPath: String
        let revocationPath: String
    }

    init?(_ document: Document, address: InstallationAddress) {
        guard !document.clientId.isEmpty, !document.scope.isEmpty, document.redirectUri == Self.redirectURI,
            let authorizationURL = address.url(path: document.authorizationPath),
            let tokenURL = address.url(path: document.tokenPath),
            let revocationURL = address.url(path: document.revocationPath)
        else { return nil }
        clientID = document.clientId
        scope = document.scope
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.revocationURL = revocationURL
    }
}

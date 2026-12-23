import Foundation

/// SHA-256 from the platform. The app uses CryptoKit, which Linux does not have.
public protocol SHA256Digest: Sendable {
    func sha256(_ data: Data) -> Data
}

public enum SignInError: Error, Equatable {
    /// The callback is not one this app asked for.
    case invalidCallback
    /// The callback belongs to another sign-in attempt, or was forged.
    case stateMismatch
    /// The server or the user refused, for example with `access_denied`.
    case refused(error: String, description: String?)
}

/// An authorization code with the secret that proves this app asked for it.
public struct AuthorizationCode: Sendable {
    let code: String
    let verifier: String
}

/// One trip through the system browser. Make a new one for every try.
public struct SignInAttempt: Sendable {
    /// The page to open in the system browser.
    public let authorizationURL: URL
    private let state: String
    private let verifier: String

    public init(endpoints: OAuthEndpoints, installationID: UUID, deviceName: String, digest: any SHA256Digest) {
        // The system generator is backed by the operating system's secure source.
        var generator = SystemRandomNumberGenerator()
        self.init(
            endpoints: endpoints, installationID: installationID, deviceName: deviceName, digest: digest,
            using: &generator)
    }

    public init(
        endpoints: OAuthEndpoints, installationID: UUID, deviceName: String, digest: any SHA256Digest,
        using generator: inout some RandomNumberGenerator
    ) {
        verifier = Self.randomText(using: &generator)
        state = Self.randomText(using: &generator)
        let query = FormEncoding.encode([
            "response_type": "code",
            "client_id": endpoints.clientID,
            "redirect_uri": OAuthEndpoints.redirectURI,
            "scope": endpoints.scope,
            "state": state,
            "code_challenge": Self.base64URL(digest.sha256(Data(verifier.utf8))),
            "code_challenge_method": "S256",
            "installation_id": installationID.uuidString.lowercased(),
            "device_name": Self.cleaned(deviceName),
        ])
        guard let url = URL(string: endpoints.authorizationURL.absoluteString + "?" + query) else {
            preconditionFailure("a checked URL with an escaped query is a URL")
        }
        authorizationURL = url
    }

    /// Reads the address the browser came back with.
    public func authorizationCode(from callback: String) throws(SignInError) -> AuthorizationCode {
        let prefix = OAuthEndpoints.redirectURI + "?"
        // A real URL is printable ASCII, and the server adds no fragment.
        guard callback.utf8.allSatisfy({ (0x21...0x7E).contains($0) && $0 != UInt8(ascii: "#") }),
            callback.hasPrefix(prefix), let fields = FormEncoding.decode(callback.dropFirst(prefix.count))
        else { throw .invalidCallback }
        // Compared as bytes: Swift strings treat some different characters as equal.
        guard let returned = fields["state"], returned.utf8.elementsEqual(state.utf8) else { throw .stateMismatch }

        switch (fields["code"], fields["error"]) {
        case (let code?, nil) where !code.isEmpty:
            return AuthorizationCode(code: code, verifier: verifier)
        case (nil, let error?) where !error.isEmpty:
            throw .refused(error: error, description: fields["error_description"])
        default:
            throw .invalidCallback
        }
    }

    /// 256 random bits as 43 characters, the shortest PKCE verifier allowed.
    private static func randomText(using generator: inout some RandomNumberGenerator) -> String {
        base64URL(Data((0..<32).map { _ in generator.next() as UInt8 }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The server takes 1 to 120 printable characters. The name is only a label in the
    /// user's session list, so it is made to fit instead of failing the sign-in.
    private static func cleaned(_ name: String) -> String {
        var printable = String.UnicodeScalarView()
        printable.append(
            contentsOf: name.unicodeScalars.filter {
                switch $0.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: false
                default: true
                }
            })
        let label = String(printable).trimmingCharacters(in: .whitespaces).prefix(120)
        return label.isEmpty ? "Unnamed device" : String(label)
    }
}

extension AuthorizationCode: CustomStringConvertible {
    public var description: String { "AuthorizationCode" }
}

extension SignInAttempt: CustomStringConvertible {
    public var description: String { "SignInAttempt" }
}

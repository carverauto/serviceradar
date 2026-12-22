import Foundation

/// The address of a ServiceRadar installation, reduced to its HTTPS origin.
///
/// Users type a bare host or paste a page URL. Both reduce to the same origin,
/// so one installation is never saved twice.
public struct InstallationAddress: Hashable, Sendable {
    public enum ParseError: Error, Equatable {
        case empty
        case insecureScheme
        case embeddedCredentials
        case invalid
    }

    /// For example `https://serviceradar.example.com` or `https://192.0.2.10:8443`.
    public let origin: String

    public init(_ input: String) throws(ParseError) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .empty }

        let candidate = text.contains("://") ? text : "https://" + text
        guard let parts = URLComponents(string: candidate) else { throw .invalid }
        guard parts.scheme?.lowercased() == "https" else { throw .insecureScheme }
        guard parts.user == nil, parts.password == nil else { throw .embeddedCredentials }
        guard let host = parts.encodedHost?.lowercased(), !host.isEmpty, !host.contains("%") else {
            throw .invalid
        }

        switch parts.port {
        case nil, 443:
            origin = "https://\(host)"
        case .some(let port) where (1...65535).contains(port):
            origin = "https://\(host):\(port)"
        default:
            throw .invalid
        }
    }
}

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

    /// The URL of a path on this installation, or nil when the text is not a plain path.
    ///
    /// Paths can come from the network, so nothing that could name another host,
    /// a query or a fragment is accepted.
    func url(path: String) -> URL? {
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.starts(with: "//".utf8),
            path.utf8.allSatisfy(Self.pathBytes.contains)
        else { return nil }
        return URL(string: origin + path)
    }

    func url(path: String, query: [String: String]) -> URL? {
        guard let page = url(path: path) else { return nil }
        guard !query.isEmpty else { return page }
        return URL(string: page.absoluteString + "?" + FormEncoding.encode(pairs: query.sorted { $0.key < $1.key }))
    }

    /// The address of a page to open in the browser, or nil when the text is not a path with
    /// at most a query. The text comes from the server and cannot name another host.
    public func pageURL(_ reference: String) -> URL? {
        let parts = reference.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = parts.first, let page = url(path: String(path)) else { return nil }
        guard parts.count == 2 else { return page }
        guard parts[1].utf8.allSatisfy({ Self.pathBytes.contains($0) || "%?".utf8.contains($0) }),
            // An escape is "%" and two digits. Foundation would escape the "%" of a broken one.
            parts[1].split(separator: "%", omittingEmptySubsequences: false).dropFirst()
                .allSatisfy({ $0.utf8.count >= 2 && $0.prefix(2).allSatisfy(\.isHexDigit) })
        else { return nil }
        return URL(string: page.absoluteString + "?" + parts[1])
    }

    private static let pathBytes = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/".utf8)
}

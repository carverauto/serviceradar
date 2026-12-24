import Foundation

/// Sends HTTP requests. Each app implements this with its platform's client.
///
/// An implementation must:
/// - return redirects (3xx) as they are and never follow them. Requests carry
///   tokens, and a redirect could send them to another host;
/// - stop reading once a body passes `maximumResponseBytes`, and fail;
/// - throw `cancelled`, and not `offline`, when the calling task was cancelled;
/// - use the system's certificate checks, with no way around them, and throw
///   `untrustedCertificate` when they refuse the server;
/// - never write headers or bodies to a log.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse
}

public enum TransportError: Error, Equatable {
    /// The installation could not be reached, or the connection broke before the
    /// whole response arrived. The server may still have handled the request.
    case offline
    /// The calling task was cancelled. The server may still have handled the request.
    case cancelled
    /// This device does not trust the server's certificate, or it is for another host.
    case untrustedCertificate
    /// Anything else, such as a body over the limit.
    case failed
}

public struct HTTPRequest: Sendable {
    public enum Method: String, Sendable {
        case get = "GET"
        case post = "POST"
    }

    public let method: Method
    public let url: URL
    public let headers: [String: String]
    public let body: Data?
    public let maximumResponseBytes: Int
    /// Changes nothing on the server, so the app may give it up and send it again.
    public let isRead: Bool

    /// A POST only reads when `isRead` says so.
    init(
        method: Method, url: URL, headers: [String: String], body: Data?, maximumResponseBytes: Int,
        isRead: Bool = false
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.maximumResponseBytes = maximumResponseBytes
        self.isRead = isRead || method == .get
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// The value of a header, whose name is given in lower case.
    public func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name }?.value }
}

// Headers and bodies hold tokens and user data, so they stay out of printed values.
extension HTTPRequest: CustomStringConvertible {
    public var description: String { "\(method.rawValue) \(url.path)" }
}

extension HTTPResponse: CustomStringConvertible {
    public var description: String { "HTTP \(status), \(body.count) bytes" }
}

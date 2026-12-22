import Foundation

public enum APIError: Error, Equatable {
    case offline
    /// This device does not trust the server's certificate, or it is for another host.
    case untrustedCertificate
    /// The server asked for a pause, of an hour at most, or cannot answer now. The session
    /// is unaffected.
    case serverUnavailable(retryAfter: TimeInterval?)
    /// There is no usable session. The user has to sign in again.
    case sessionEnded
    case forbidden
    case notFound
    /// The server cannot do what was asked, such as run a query with a mistake. The reason is
    /// a text for the user or a code such as `starrocks_required`.
    case rejected(reason: String?)
    /// The device refused to read or write the stored tokens, for example while locked.
    case storageUnavailable
    /// The calling task was cancelled. Not a failure, so there is nothing to show.
    case cancelled
    /// The installation was updated, or put back, to a level this app does not support.
    case incompatible(APILevelMismatch)
    /// Any other answer. The status is nil when there was no usable response.
    case unexpected(status: Int?)
}

extension HTTPTransport {
    /// Sends a request and turns transport failures into API errors.
    func response(to request: HTTPRequest) async throws(APIError) -> HTTPResponse {
        let response: HTTPResponse
        do {
            response = try await send(request)
        } catch {
            switch error {
            case .offline: throw APIError.offline
            case .cancelled: throw APIError.cancelled
            case .untrustedCertificate: throw APIError.untrustedCertificate
            case .failed: throw APIError.unexpected(status: nil)
            }
        }
        guard response.body.count <= request.maximumResponseBytes else {
            throw .unexpected(status: response.status)
        }
        return response
    }
}

extension HTTPResponse {
    /// A longer pause is a mistake, and must not stop the app for days.
    private static let longestPause = 3600

    /// The body of a successful response. A 401 is only `unexpected` here: whether the
    /// session is over is for `Session` to find out.
    func successBody() throws(APIError) -> Data {
        switch status {
        case 200..<300: return body
        case 403: throw .forbidden
        case 404: throw .notFound
        case 429, 500..<600: throw .serverUnavailable(retryAfter: retryAfter)
        default: throw .unexpected(status: status)
        }
    }

    /// The pause in seconds. The date form of the header is not used by the server.
    private var retryAfter: TimeInterval? {
        guard let value = headers.first(where: { $0.key.lowercased() == "retry-after" })?.value,
            let seconds = Int(value), seconds >= 0
        else { return nil }
        return TimeInterval(min(seconds, Self.longestPause))
    }
}

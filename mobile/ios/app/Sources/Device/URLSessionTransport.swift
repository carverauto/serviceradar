import Foundation
import ServiceRadarAppModel
import ServiceRadarCore

/// Sends requests with the system's client and its certificate checks. It keeps no cookies,
/// no cache and no credentials.
struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration)
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        var message = URLRequest(url: request.url)
        message.httpMethod = request.method.rawValue
        message.httpBody = request.body
        for (name, value) in request.headers { message.setValue(value, forHTTPHeaderField: name) }
        do {
            let (bytes, response) = try await session.bytes(for: message, delegate: RedirectRefusal())
            // Ends the connection when the body is over the limit.
            defer { bytes.task.cancel() }
            guard let answer = response as? HTTPURLResponse else { throw TransportError.failed }
            let body = try await bytes.collected(upTo: request.maximumResponseBytes)
            return HTTPResponse(status: answer.statusCode, headers: Self.headers(of: answer), body: body)
        } catch {
            throw TransportError(error)
        }
    }

    private static func headers(of answer: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for case (let name as String, let value as String) in answer.allHeaderFields { headers[name] = value }
        return headers
    }
}

/// The app gets the redirect itself as the answer.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

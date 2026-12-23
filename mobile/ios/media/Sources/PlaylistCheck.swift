import Foundation
import ServiceRadarPlaylist

/// Asks for a playlist before the player does. The player does not say that a ticket was refused, and it would
/// follow addresses to other servers.
struct PlaylistCheck {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    func callAsFunction(_ playlist: URL) async -> RecordingFailure? {
        guard let (body, answer) = try? await session.data(from: playlist, delegate: RedirectRefusal()),
            let status = (answer as? HTTPURLResponse)?.statusCode
        else { return .unreachable }
        switch status {
        case 200:
            return staysOnServer(playlist: String(decoding: body, as: UTF8.self), from: playlist) ? nil : .unplayable
        case 403: return .refused
        case 429, 500...: return .unreachable
        default: return .unplayable
        }
    }
}

private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

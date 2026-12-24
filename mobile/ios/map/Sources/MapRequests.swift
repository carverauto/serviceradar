import Foundation
import MapLibre
import Synchronization

/// What a server has answered to a request of a map.
public struct MapAnswer: Sendable {
    fileprivate let body: Data
    fileprivate let response: URLResponse
}

/// From now on `gate` decides when a map asks a server, and calls what it is given for that. MapLibre has a network
/// client of its own, so nothing else in the app sees these requests.
///
/// Call it before the first use of MapLibre, which keeps the configuration that it finds then.
@MainActor public func routeMapRequests(
    through gate: @escaping @Sendable (@escaping @Sendable () async throws -> MapAnswer) async throws -> MapAnswer
) {
    let network = MLNNetworkConfiguration.sharedManager
    let configuration = network.sessionConfiguration ?? .default
    // It keeps a copy of the configuration, so its requests do not come back to the class below, and end in time.
    let session = URLSession(configuration: configuration)
    MapRequest.send.withLock {
        $0 = { request in
            try await gate {
                let (body, response) = try await session.data(for: request)
                return MapAnswer(body: body, response: response)
            }
        }
    }
    configuration.protocolClasses = [MapRequest.self]
    // The time limits count above, from when a request is sent. Here they would also count the wait for `gate`, and
    // MapLibre never asks again for a tile that failed.
    configuration.timeoutIntervalForRequest = .infinity
    configuration.timeoutIntervalForResource = .infinity
    network.sessionConfiguration = configuration
}

/// A request of MapLibre. URLSession makes it, and wants to hear from it on the thread that starts it.
private final class MapRequest: URLProtocol {
    static let send = Mutex<(@Sendable (URLRequest) async throws -> MapAnswer)?>(nil)

    /// Nil after the end.
    private var sending: Task<Void, Never>?
    private var answer: Result<MapAnswer, any Error>?

    override class func canInit(with request: URLRequest) -> Bool {
        let scheme = request.url?.scheme?.lowercased()
        return scheme == "https" || scheme == "http"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let send = Self.send.withLock({ $0 }) else { return }
        let request = self.request
        let thread = Thread.current
        sending = Task {
            let answer: Result<MapAnswer, any Error>
            do { answer = .success(try await send(request)) } catch { answer = .failure(error) }
            handOver(answer, to: thread)
        }
    }

    override func stopLoading() {
        sending?.cancel()
        sending = nil
    }

    private func handOver(_ answer: Result<MapAnswer, any Error>, to thread: Thread) {
        self.answer = answer
        perform(#selector(deliver), on: thread, with: nil, waitUntilDone: false)
    }

    @objc private func deliver() {
        guard sending != nil, let answer else { return }
        switch answer {
        case .success(let answer):
            client?.urlProtocol(self, didReceive: answer.response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

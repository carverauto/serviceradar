import Foundation
import ServiceRadarCore
import Testing

/// Keeps every request until the test answers it.
actor HeldTransport: HTTPTransport {
    private(set) var requests: [HTTPRequest] = []
    private var waiting: [CheckedContinuation<Result<HTTPResponse, TransportError>, Never>?] = []

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        let answer = await withCheckedContinuation { continuation in
            requests.append(request)
            waiting.append(continuation)
        }
        return try answer.get()
    }

    /// The first requests, once there are this many.
    func received(_ count: Int) async throws -> [HTTPRequest] {
        for _ in 0..<100_000 where requests.count < count { await Task.yield() }
        try #require(requests.count == count)
        return requests
    }

    func answer(_ request: Int, _ answer: Result<HTTPResponse, TransportError>) {
        waiting[request]?.resume(returning: answer)
        waiting[request] = nil
    }
}

import Foundation
import ServiceRadarCore
import Synchronization

/// Between the app and the network. While it holds, requests stay on the phone, as when the system stops the app
/// before they are sent. One that the app gives up is never sent.
final class PhoneLine: HTTPTransport {
    private struct Held {
        let id: UUID
        let path: String
        let isSent: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var isHolding = false
        var held: [Held] = []
        var sent: [String] = []
    }

    private let state = Mutex(State())
    private let server: any HTTPTransport
    private let (arrivals, arrived) = AsyncStream<String>.makeStream()

    init(to server: any HTTPTransport) { self.server = server }

    /// The paths of the requests that wait, and of those that are sent.
    var held: [String] { state.withLock { $0.held.map(\.path) } }
    var sent: [String] { state.withLock { $0.sent } }

    func hold() { state.withLock { $0.isHolding = true } }

    /// Sends what waits now. Later requests wait again.
    func letGo() {
        let waiting = state.withLock { state in
            defer { state.held = [] }
            state.sent += state.held.map(\.path)
            return state.held
        }
        for request in waiting { request.isSent.resume(returning: true) }
    }

    /// Waits for the next request that is held, and returns its path.
    func nextHeld() async -> String? { await arrivals.first { _ in true } }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        guard await isSent(request.url.path) else { throw .cancelled }
        return try await server.send(request)
    }

    private func isSent(_ path: String) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer: Bool? = state.withLock { state in
                    if Task.isCancelled { return false }
                    guard state.isHolding else {
                        state.sent.append(path)
                        return true
                    }
                    state.held.append(Held(id: id, path: path, isSent: continuation))
                    return nil
                }
                if let answer { continuation.resume(returning: answer) } else { arrived.yield(path) }
            }
        } onCancel: {
            let given = state.withLock { state in
                state.held.firstIndex { $0.id == id }.map { state.held.remove(at: $0) }
            }
            given?.isSent.resume(returning: false)
        }
    }
}

import Foundation
import ServiceRadarCore
import Synchronization

/// One run of the app. Once stopped, its session reaches neither the network nor the
/// storage, so what it still does cannot affect the run after it.
final class AppProcess: HTTPTransport, TokenStore {
    private let id: Int
    private let server: FakeServer
    private let store: MemoryStore
    private let isRunning = Mutex(true)

    init(server: FakeServer, store: MemoryStore) async {
        self.server = server
        self.store = store
        id = await server.startApp()
    }

    func stop() { isRunning.withLock { $0 = false } }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        try await server.send(request, from: id)
    }

    func load() throws -> TokenPair? { try whileRunning { try store.load() } }
    func save(_ tokens: TokenPair) throws { try whileRunning { try store.save(tokens) } }
    func clear() throws { try whileRunning { try store.clear() } }

    private func whileRunning<Value: Sendable>(_ body: () throws -> Value) throws -> Value {
        try isRunning.withLock {
            guard $0 else { throw MemoryStore.Unavailable() }
            return try body()
        }
    }
}

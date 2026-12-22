import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Synchronization

final class MemoryStorage: InstallationStorage {
    struct Unavailable: Error {}

    /// What the device can refuse to read, write or delete.
    enum Part: CaseIterable { case list, tokens, data, queries }

    struct Content {
        var list: Data?
        var tokens: [UUID: TokenPair] = [:]
        var data: Set<UUID> = []
        var queries: [UUID: Data] = [:]
        var locked: Set<Part> = []
        /// The device can still delete them.
        var areTokensUnreadable = false
    }

    private let state = Mutex(Content())

    var content: Content { state.withLock { $0 } }
    func change(_ edit: (inout Content) -> Void) { state.withLock { edit(&$0) } }
    func lock(_ part: Part) { state.withLock { _ = $0.locked.insert(part) } }
    func unlock() { state.withLock { $0.locked = [] } }

    func loadList() throws -> Data? { try use(.list) { $0.list } }
    func saveList(_ document: Data) throws { try use(.list) { $0.list = document } }
    func tokens(for id: UUID) -> any TokenStore { Tokens(storage: self, id: id) }
    func deleteData(for id: UUID) throws { try use(.data) { _ = $0.data.remove(id) } }

    func loadSavedQueries(for id: UUID) throws -> Data? { try use(.queries) { $0.queries[id] } }
    func saveSavedQueries(_ document: Data, for id: UUID) throws { try use(.queries) { $0.queries[id] = document } }
    func deleteSavedQueries(for id: UUID) throws { try use(.queries) { $0.queries[id] = nil } }

    func deleteAll() throws {
        try use(.queries) { $0.queries = [:] }
        try use(.tokens) { $0.tokens = [:] }
        try use(.data) { $0.data = [] }
        try use(.list) { $0.list = nil }
    }

    fileprivate func use<Value: Sendable>(_ part: Part, _ body: (inout Content) -> Value) throws -> Value {
        try state.withLock {
            guard !$0.locked.contains(part) else { throw Unavailable() }
            return body(&$0)
        }
    }

    private struct Tokens: TokenStore {
        let storage: MemoryStorage
        let id: UUID

        func load() throws -> TokenPair? {
            if storage.content.areTokensUnreadable { throw Unavailable() }
            return try storage.use(.tokens) { $0.tokens[id] }
        }
        func save(_ tokens: TokenPair) throws { try storage.use(.tokens) { $0.tokens[id] = tokens } }
        func clear() throws { try storage.use(.tokens) { $0.tokens[id] = nil } }
    }
}

import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Synchronization

final class MemoryStorage: InstallationStorage, LockStorage {
    struct Unavailable: Error {}

    /// What the device can refuse to read, write or delete.
    enum Part: CaseIterable { case list, tokens, data, tiles, queries }

    struct Content {
        var list: Data?
        var tokens: [UUID: TokenPair] = [:]
        var data: Set<UUID> = []
        var queries: [UUID: Data] = [:]
        /// How often the map tiles were deleted.
        var tileDeletions = 0
        var locked: Set<Part> = []
        /// The setting of the app lock.
        var lock: Data?
        var isLockUnavailable = false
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
    func deleteMapTiles() async throws { try use(.tiles) { $0.tileDeletions += 1 } }

    func loadSavedQueries(for id: UUID) throws -> Data? { try use(.queries) { $0.queries[id] } }
    func saveSavedQueries(_ document: Data, for id: UUID) throws { try use(.queries) { $0.queries[id] = document } }
    func deleteSavedQueries(for id: UUID) throws { try use(.queries) { $0.queries[id] = nil } }

    func loadLock() throws -> Data? {
        if content.isLockUnavailable { throw Unavailable() }
        return content.lock
    }
    func saveLock(_ document: Data?) throws {
        if content.isLockUnavailable { throw Unavailable() }
        change { $0.lock = document }
    }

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

/// The system, which stops an app that is off the screen and has not asked for more time.
@MainActor final class SystemTime: BackgroundTime {
    /// How many times the app has asked and not ended it.
    private(set) var held = 0

    func begin() -> @MainActor () -> Void {
        held += 1
        return { self.held -= 1 }
    }
}

/// The device as its lock sees it: a clock, and a user who may know the passcode.
@MainActor final class PasscodeUser: DeviceAuthentication {
    var time = DeviceTime(boot: "boot-1", millis: 1_000_000)
    var answer = AuthenticationAnswer.passed
    /// What happens before the user answers.
    var whileAsked: @MainActor () -> Void = {}
    private(set) var questions: [LockQuestion] = []

    func ask(_ question: LockQuestion) async -> AuthenticationAnswer {
        questions.append(question)
        whileAsked()
        return answer
    }

    func lock(_ storage: MemoryStorage) -> AppLock {
        AppLock(storage: storage, now: { self.time }, authentication: self)
    }

    /// The user does something else for some seconds.
    func leave(_ app: AppModel, for seconds: Int) {
        app.leftScreen()
        time.millis += Int64(seconds) * 1_000
        app.lock.returned()
        app.refresh()
    }
}

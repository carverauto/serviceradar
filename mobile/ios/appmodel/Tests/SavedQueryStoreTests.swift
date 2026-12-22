import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarExplore
import Testing

/// The saved queries of an installation can hold names and addresses of its devices.
@MainActor @Suite struct SavedQueryStoreTests {
    private let device = AppFixture()

    private func store(_ host: String) async throws -> SavedQueryStore {
        try await device.signIn(to: host)
        let store = try #require(device.app.screens).savedQueries
        store.load()
        return store
    }

    @Test func theUserAgreesBeforeAQueryIsReplaced() async throws {
        let store = try await store("host01.example.com")
        #expect(store.save("in:logs", as: " ") == .nameNotAllowed && store.save("in:logs", as: "A ") == .saved)
        #expect(store.save("in:events", as: "A") == .nameIsTaken && store.save("in:devices", as: "B") == .saved)
        #expect(store.queries?.named("A")?.text == "in:logs")
        #expect(store.save("in:events", as: "A", replacing: true) == .saved)
        #expect(store.queries?.all.map(\.text) == ["in:events", "in:devices"])
        let first = try #require(store.queries?.named("A"))
        #expect(store.rename(first, to: "B") == .nameIsTaken && store.rename(first, to: "A") == .saved)
        #expect(store.rename(first, to: "C") == .saved && store.delete(first) == .saved)
        #expect(store.queries?.all.map(\.name) == ["B"])
    }

    @Test func aQueryThatWasNotStoredIsNotShown() async throws {
        let store = try await store("host01.example.com")
        #expect(store.save("in:logs", as: "A") == .saved)
        device.storage.lock(.queries)
        #expect(store.save("in:events", as: "B") == .notStored)
        #expect(store.queries?.all.map(\.name) == ["A"])
        device.storage.unlock()
        #expect(store.save("in:events", as: "B") == .saved)
    }

    /// A newer app may have written them.
    @Test func queriesThatCannotBeReadAreKeptUntilTheUserDeletesThem() async throws {
        let installation = try await device.signIn(to: "host01.example.com")
        let document = Data(#"{"version":2}"#.utf8)
        device.storage.change { $0.queries[installation.id] = document }
        let store = try #require(device.app.screens).savedQueries
        #expect(store.save("in:logs", as: "A") == .unreadable && store.isUnreadable)
        #expect(device.storage.content.queries[installation.id] == document)
        store.deleteAll()
        #expect(!store.isUnreadable && store.save("in:logs", as: "A") == .saved)
    }

    @Test func theyGoWithTheirInstallation() async throws {
        #expect(try await store("host01.example.com").save("in:logs", as: "A") == .saved)
        let first = try device.shown("host01.example.com")
        let store = try await store("host02.example.com")
        #expect(store.queries?.all.isEmpty == true && store.save("in:events", as: "B") == .saved)
        let second = try device.shown("host02.example.com")

        device.app.remove(first)
        try await device.settle()
        #expect(device.storage.content.queries.keys.map(\.self) == [second.id])

        // What cannot be deleted is not called signed out.
        device.storage.lock(.queries)
        device.app.signOut()
        try await device.settle()
        guard case .failed(.storageUnavailable, _) = device.app.state else { return #expect(Bool(false)) }
        device.storage.unlock()
        device.app.retry()
        try await device.settle()
        #expect(device.storage.content.queries.isEmpty && device.app.state == .signIn(second, nil))
    }
}

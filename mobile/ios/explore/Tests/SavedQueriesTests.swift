import Foundation
import Testing

@testable import ServiceRadarExplore

@Suite struct SavedQueriesTests {
    // Whole seconds, as they are stored.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func eachUserOfAnInstallationHasTheirOwn() throws {
        var first = SavedQueries(user: "a")
        first.save("in:logs", as: "Logs", at: now)
        var second = try SavedQueries(user: "b", document: first.document())
        #expect(second.all.isEmpty)
        second.save("in:events", as: "Logs", at: now)
        first = try SavedQueries(user: "a", document: second.document())
        #expect(first.all.map(\.text) == ["in:logs"])
        #expect(try SavedQueries(user: "b", document: second.document()) == second)
    }

    @Test func aNameIsThereOnce() throws {
        var queries = SavedQueries(user: "a")
        for (text, name) in [("1", "A"), ("2", "B"), ("3", "A")] { queries.save(text, as: name, at: now) }
        #expect(queries.all.map(\.text) == ["3", "2"])
        let id = try #require(queries.named("B")).id
        queries.rename(id, to: "A")
        #expect(queries.all.map(\.name) == ["A", "B"])
        queries.rename(id, to: "C")
        #expect(queries.all.map(\.name) == ["A", "C"] && queries.named("C")?.text == "2")
        queries.delete(id)
        #expect(queries.all.map(\.name) == ["A"])
    }

    @Test func thereIsRoomForAHundred() {
        var queries = SavedQueries(user: "a")
        for number in 0..<SavedQueries.most { queries.save("\(number)", as: "\(number)", at: now) }
        #expect(!queries.hasRoom(for: "new") && queries.hasRoom(for: "5"))
        queries.save("new", as: "new", at: now)
        queries.save("changed", as: "5", at: now)
        #expect(queries.all.count == SavedQueries.most && queries.all.first?.text == "changed")
        #expect(queries.named("new") == nil)
    }

    @Test(arguments: [
        ("  Errors \n", "Errors"), (" ", nil), (String(repeating: "a", count: 81), nil),
        (String(repeating: "é", count: 80), String(repeating: "é", count: 80)),
    ])
    func aNameIsATextOfLimitedLength(typed: String, name: String?) { #expect(SavedQueries.name(typed) == name) }

    /// A newer app may have written it, so nothing may overwrite it.
    @Test(arguments: ["", "[]", #"{"version":2,"users":{}}"#, #"{"version":1,"users":{"b":[{"id":"x"}]}}"#])
    func aDocumentThatCannotBeReadIsNotTakenForAnEmptyOne(document: String) {
        #expect(throws: SavedQueries.Unreadable.self) {
            try SavedQueries(user: "a", document: Data(document.utf8))
        }
    }
}

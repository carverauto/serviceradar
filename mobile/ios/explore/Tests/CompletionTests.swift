import Foundation
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

@Suite struct CompletionTests {
    private static let catalog = """
        {"version":1,"control_tokens":["limit:","sort:","time:"],"entities":{
          "devices":{"fields":{"filter":["hostname","ip","is_active"],"sort":["ip"]},
            "enums":{"availability":["unknown","available","unavailable"]}},
          "logs":{"fields":{"filter":["severity","service_name"]},"added_later":3},
          "odd":{"fields":[],"enums":null}}}
        """

    /// The cursor stands at the "|".
    @Test(
        arguments: [
            ("in:d|", ["in:devices"], "in:devices|"), ("|", [], nil),
            ("in:|", ["in:devices", "in:logs", "in:odd"], nil),
            ("i|", ["in:"], "in:|"), ("IN:L|", ["IN:logs"], "IN:logs|"),
            ("in:devices i| sort:ip:asc", ["in:", "ip:", "is_active:"], "in:devices in:| sort:ip:asc"),
            ("in:devices availability:un|", ["availability:unavailable", "availability:unknown"], nil),
            ("in:logs s|", ["service_name:", "severity:", "sort:"], nil), ("in:logs x|", [], nil),
            // Of what the query searches, and not of the word before the cursor.
            ("host| in:devices", ["hostname:"], "hostname:| in:devices"), ("in:odd h|", [], nil),
            ("in:devices availability:available|", [], nil),
        ] as [(String, [String], String?)])
    func offersTheWordsThatStartSo(text: String, words: [String], first: String?) throws {
        let catalog = try SRQLCatalog(document: Data(Self.catalog.utf8))
        let place = try #require(text.firstIndex(of: "|"))
        var typed = text
        typed.remove(at: place)
        let cursor = typed.index(typed.startIndex, offsetBy: text.distance(from: text.startIndex, to: place))
        let completion = Completion(catalog, typed, at: cursor)
        #expect(completion.words == words)
        guard let first else { return }
        var (changed, end) = completion.applying(try #require(completion.words.first), to: typed)
        changed.insert("|", at: end)
        end = changed.endIndex
        #expect(changed == first)
    }

    @Test func thereAreAtMostEight() throws {
        let entities = (0..<20).map { #""e\#($0)":{}"# }.joined(separator: ",")
        let catalog = try SRQLCatalog(
            document: Data(#"{"control_tokens":[],"entities":{\#(entities)}}"#.utf8))
        let text = "in:e"
        #expect(Completion(catalog, text, at: text.endIndex).words.count == Completion.most)
    }
}

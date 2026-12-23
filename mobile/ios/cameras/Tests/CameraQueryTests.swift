import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore
import Testing

@testable import ServiceRadarCameras

/// The camera list writes the queries that the server and both apps share.
@Suite struct CameraQueryTests {
    private struct Example: Decodable {
        let id: String
        let list: String?
        let choices: [String: String]
        let search: String?
        let text: String
    }

    @Test func writesTheQueriesOfTheContract() throws {
        let examples = try JSONDecoder().decode([Example].self, from: contract("queries"))
        var unused = Set(CameraQuery().groups(vendors: [])[0].choices.map(\.title))
        for example in examples where example.list == "cameras" {
            var query = CameraQuery()
            for (group, choice) in example.choices {
                query.choose(choice, in: group)
                unused.remove(choice)
            }
            query.setSearch(example.search ?? "")
            #expect(query.text == example.text, "\(example.id)")
        }
        #expect(unused == [], "no example has these choices")
    }

    /// Another page must not move the cameras that the user looks at.
    @Test func camerasThatAreNotOnlineStandFirstOnTheirPage() throws {
        let pages = try [["online", "", "degraded", "offline", "online"], ["online", "offline"]].map { states in
            let rows = states.map { JSONValue.object(["availability_status": .string($0)]) }
            return try SRQLResult(document: JSONEncoder().encode(["results": rows]))
        }
        let context = RowContext(formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_US")), now: Date())
        func order(_ pages: [SRQLResult]) -> [String?] {
            faultsFirst(RowPages.cameras.rows(pages, context), pages: pages.map(\.rows.count)).map(\.row.value)
        }
        let first = ["Offline", "Degraded", "Unknown", "Online", "Online"]
        #expect(order([pages[0]]) == first)
        #expect(order(pages) == first + ["Offline", "Online"])
    }
}

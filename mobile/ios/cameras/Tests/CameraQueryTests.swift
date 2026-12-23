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

    /// The list of all cameras begins with those that are not online.
    @Test func writesTheQueriesOfTheFirstPage() throws {
        struct Example: Decodable { let id, text: String }
        let examples = try JSONDecoder().decode([Example].self, from: contract("page_queries"))
        let texts = Dictionary(uniqueKeysWithValues: examples.map { ($0.id, $0.text) })
        #expect(CameraQuery.notOnlineFirst == texts["cameras_not_online_first"])
        #expect(CameraQuery.online == texts["cameras_online"])
    }
}

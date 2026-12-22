import Foundation
import PropertyBased
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

/// The chips and the text of a query say the same.
@Suite struct ExploreQueryTests {
    /// What users and rows can put into a query, with everything that means something to the parser.
    static let pieces = [
        "host01", "192.0.2.10", "192.0.2.0/24", "2001:db8::1", "192.0.", "00:00:5E:00:53:01", " ", "  ", "\"", "'", "`",
        "\\", "(", ")", "[", ",", ":", "%", "<", ">", "\n", "\r\n", "\u{301}", "é", "sort:", "in:logs", "time:last_1h",
        "0123456789ABCDEF0123456789abcdef",
    ]

    private static let text = Gen<String?>.element(of: pieces).map { $0 ?? "" }.array(of: 0...4).map { $0.joined() }

    @Test func aQueryThatIsReadBackIsTheSame() async {
        var searched = 0
        let numbers = Gen.int(in: 0...1000).array(of: 5)
        await propertyCheck(count: 3000, input: Self.text, Self.text, numbers) { search, id, numbers in
            let list = ExploreList.allCases[numbers[0] % ExploreList.allCases.count]
            var query = ExploreQuery(list)
            for (group, number) in zip(list.groups, numbers[1...]) {
                let choices = [nil] + group.choices.map(\.title)
                query.choose(choices[number % choices.count], in: group.title)
            }
            query.setTime(TimeRange.allCases[numbers[3] % TimeRange.allCases.count])
            if query.setSearch(search), !query.search.isEmpty { searched += 1 }
            if numbers[4] % 2 == 0, !id.isEmpty {
                query.scope = .device(id, names: numbers[4] % 4 == 0 ? ["host01.example.com", id] : [], in: list)
            }
            #expect(ExploreQuery.read(list, query.text) == query, "\(query.text)")
            // The order of the parts does not matter.
            let turned = SRQLText.tokens(query.text).reversed().joined(separator: "  ")
            #expect(ExploreQuery.read(list, turned) == query, "\(turned)")
        }
        #expect(searched > 0)
    }

    /// Any text gives chips that say all of it, or none.
    @Test func chipsNeverLeaveOutAPartOfAText() async {
        let parts =
            ExploreList.allCases.flatMap { list in
                ["in:\(list.entity)", list.sort] + list.groups.flatMap { $0.choices.flatMap(\.tokens) }
            } + [
                "time:last_1h", "time:last_24h", "time:last_2h", "hostname:\"%a b%\"", "hostname:\"a\"", "body:\"%x%\"",
                "device_uid:\"a\"", "device_uid:(\"a\",\"b\")", "device_uid:()", "ip:\"192.0.2.10\"", "limit:5", "up",
                "device_uid:(\"a\", \"b\")",
            ]
        var (read, custom) = (0, 0)
        let part = Gen<String?>.element(of: parts).map { $0 ?? "" }
        await propertyCheck(count: 3000, input: Gen.int(in: 0...6), part.array(of: 0...3)) { index, parts in
            let list = ExploreList.allCases[index]
            let text = ([ExploreQuery(list).text] + parts).joined(separator: " ")
            guard let query = ExploreQuery.read(list, text) else {
                custom += 1
                return
            }
            read += 1
            #expect(SRQLText.tokens(query.text).sorted() == SRQLText.tokens(text).sorted(), "\(text)")
        }
        #expect(read > 0 && custom > 0)
    }

    @Test(arguments: [
        "", "in:logs", "in:logs time:last_24h", "time:last_24h sort:timestamp:desc", "in:logs sort:timestamp:desc",
        "in:logs in:logs time:last_24h sort:timestamp:desc", "in:events time:last_24h sort:time:desc",
        "in:logs time:last_24h time:last_1h sort:timestamp:desc", "in:logs time:last_24h sort:timestamp:asc",
        "in:logs time:last_24h sort:timestamp:desc body:\"%a%\" body:\"%b%\"",
        "in:logs time:last_24h sort:timestamp:desc severity:(warning,warn) severity_match:any",
        "in:logs time:last_24h sort:timestamp:desc body:%a%", "in:logs time:last_24h sort:timestamp:desc body:\"a\"",
        "in:logs time:last_24h sort:timestamp:desc body:\"%a%", "IN:logs time:last_24h sort:timestamp:desc",
    ])
    func aTextTheChipsCannotSayIsCustom(text: String) {
        #expect(ExploreQuery.read(.logs, text) == nil)
    }

    /// Some devices have their address as their name.
    @Test func aDeviceIsNamedOnceInItsEvents() {
        let row: SRQLRow = ["hostname": .string("192.0.2.10"), "ip": .string("192.0.2.10")]
        #expect(ExploreQuery.Scope.device("d1", row: row, in: .events)?.values == ["d1", "192.0.2.10"])
    }

    @Test func whatCannotBeSearchedForLeavesTheSearchAsItWas() {
        var flows = ExploreQuery(.flows)
        #expect(flows.setSearch(" 192.0.2.0/24\n") && flows.search == "192.0.2.0/24")
        for text in ["host01", "192.0.2.", "192.0.2.0/33", "192.0.2.0/", "192.0.2.0/24/24", "/24"] {
            #expect(!flows.setSearch(text) && flows.search == "192.0.2.0/24")
            #expect(ExploreList.flows.searchNote(for: text) != nil)
        }
        #expect(flows.setSearch("2001:db8::/32") && flows.search == "2001:db8::/32")
        #expect(flows.setSearch(" ") && flows.search.isEmpty && ExploreList.flows.searchNote(for: " ") == nil)

        var traces = ExploreQuery(.traces)
        #expect(!traces.setSearch(">5") && traces.setSearch("0123456789ABCDEF0123456789ABCDEF"))
        #expect(traces.text.contains("trace_id:\"0123456789abcdef0123456789abcdef\""))
    }
}

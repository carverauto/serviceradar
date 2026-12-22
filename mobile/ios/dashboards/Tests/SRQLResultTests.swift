import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@Suite struct SRQLResultTests {
    @Test func rowsKeepTheirAliases() throws {
        let result = try SRQLResult(document: example("srql"))
        #expect(result.columns == ["hostname", "device_id", "tags"])
        #expect(result.rows.map { $0["hostname"] } == [.string("host01"), .null])
        #expect(result.rows.map { $0["uid"] } == [.string("example:1"), .string("example:2")])
        // Names inside a value are data and stay as they are.
        #expect(result.rows.first?["tags"] == .object(["site_code": .string("SITE01")]))
        #expect(result.next == "cursor-2")
        #expect(result.notice == "The vulnerability data is old.")
    }

    /// The server sends one-column rows bare or named, and leaves the schema out for some entities.
    @Test(
        arguments: [
            (
                #"[5,null,"up"]"#, #"["total"]"#, ["total"],
                [["total": .integer(5)], ["total": .null], ["total": .string("up")]]
            ),
            (#"[{"total":5}]"#, #"["total"]"#, ["total"], [["total": .integer(5)]]),
            (#"[{"a":1}]"#, #"["tags"]"#, ["tags"], [["tags": .object(["a": .integer(1)])]]),
            (#"[{"b":1},{"a":2}]"#, nil, ["a", "b"], [["b": .integer(1)], ["a": .integer(2)]]),
            (#"[5]"#, nil, ["value"], [["value": .integer(5)]]),
            (#"[5,{"a":1,"b":2}]"#, #"["a","b"]"#, ["a", "b"], [["a": .integer(1), "b": .integer(2)]]),
            (#"[]"#, #"["a","b"]"#, ["a", "b"], []),
            (#"[{"a":1}]"#, #"["b","a","b",5]"#, ["b", "a"], [["a": .integer(1)]]),
            (#"[]"#, nil, [], []),
        ] as [(String, String?, [String], [[String: JSONValue]])])
    func namesEveryValue(results: String, schema: String?, columns: [String], rows: [[String: JSONValue]]) throws {
        let schema = schema.map { #","schema":{"columns":\#($0)}"# } ?? ""
        let document = #"{"results":\#(results),"pagination":{"next_cursor":null}\#(schema),"error":null}"#
        let result = try SRQLResult(document: Data(document.utf8))
        #expect(result.columns == columns)
        #expect(result.rows == rows)
        #expect(result.next == nil && result.notice == nil)
    }

    /// The rows are what the user asked for. What only helps to show them must not cost them.
    @Test(arguments: [
        #""schema":5,"pagination":"x","notice":{}"#, #""schema":{"columns":5},"pagination":{"next_cursor":7}"#,
        #""schema":null,"pagination":null,"notice":null"#, #""pagination":{"next_cursor":""}"#,
    ])
    func aMalformedExtraDoesNotCostTheRows(extras: String) throws {
        let result = try SRQLResult(document: Data(#"{"results":[{"a":1}],\#(extras)}"#.utf8))
        #expect(result.columns == ["a"] && result.rows == [["a": .integer(1)]])
        #expect(result.next == nil && result.notice == nil)
    }
}

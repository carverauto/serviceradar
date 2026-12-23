import PropertyBased
import Testing

@testable import ServiceRadarExplore

@Suite struct SRQLTextTests {
    @Test(
        arguments: [
            ("in:logs  time:last_1h\n", ["in:logs", "time:last_1h"]),
            ("body:\"a b\" x", ["body:\"a b\"", "x"]),
            (#"body:"a \" b" x"#, [#"body:"a \" b""#, "x"]),
            // Outside quotes a backslash protects nothing.
            (#"a\" b" c"#, [#"a\" b""#, "c"]),
            ("status:(a, b) time:[a , b]", ["status:(a, b)", "time:[a , b]"]),
            ("a:`b c` d:'e \" f'", ["a:`b c`", "d:'e \" f'"]),
            // What is open runs to the end, and what was never open closes nothing.
            ("a:\"b c", ["a:\"b c"]), ("a:(b c", ["a:(b c"]), ("a) b", ["a)", "b"]),
            ("a\u{a0}b\u{2028}c", ["a", "b", "c"]), ("", []),
            // One character for a person, and still a quote for the parser.
            ("a:\"\u{301} b\" c", ["a:\"\u{301} b\"", "c"]),
        ])
    func splitsAsTheServerDoes(text: String, tokens: [String]) { #expect(SRQLText.tokens(text) == tokens) }

    /// Whatever a user or a row has in a value, it stays this one value.
    @Test func aQuotedValueStaysWhole() async {
        let piece = Gen<String?>.element(of: ExploreQueryTests.pieces).map { $0 ?? "" }
        await propertyCheck(count: 2000, input: piece.array(of: 0...6).map { $0.joined() }) { value in
            let token = "hostname:\(SRQLText.quoted(value))"
            let tokens = SRQLText.tokens("in:devices \(token) sort:hostname:asc")
            #expect(tokens.count == 3 && Array(tokens[1].utf8) == Array(token.utf8))
            #expect(SRQLText.value(token).map { Array($0.utf8) } == Array(value.utf8))
        }
    }

    @Test(
        arguments: [
            ("in:logs limit:20", 20), ("limit:5 LIMIT:\"7\"", 7), ("limit:0", nil), ("limit:-1", nil), ("limit:x", nil),
            ("body:\"limit:5\"", nil), ("limit:99999999999999999999", .max),
        ] as [(String, Int?)])
    func theLimitIsTheLastOne(text: String, limit: Int?) { #expect(SRQLText.limit(text) == limit) }

    @Test(
        arguments: [
            ("in:logs", .logs), ("in:devices IN:events x", .events), ("in:otel_metrics", .metrics),
            // The answer has other rows, or it is another name for the list.
            ("in:logs stats:count()", nil), ("in:logs rollup_stats:severity", nil), ("in:logs bucket:5m", nil),
            ("in:logs downsample:5m", nil), ("in:interfaces", nil), ("logs", nil), ("", nil),
        ] as [(String, ExploreList?)])
    func aListOpensOnlyForItsOwnRows(text: String, list: ExploreList?) { #expect(ExploreList.of(text) == list) }
}

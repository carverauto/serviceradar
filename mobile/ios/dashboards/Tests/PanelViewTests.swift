import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// What a panel shows for each answer of the server.
@Suite struct PanelViewTests {
    private let one = #"{"kind":"value","value":1,"text":"1","unit":null,"label":null,"severity":null,"trend":null}"#

    private func figure(_ data: String) throws -> PanelView.Figure {
        guard case .figure(let figure) = try panelBody(data) else { throw CancellationError() }
        return figure
    }

    private func rows(_ data: String) throws -> [RowView] {
        guard case .rows(let rows, _) = try panelBody(data) else { throw CancellationError() }
        return rows
    }

    @Test func aPanelWithoutAnAnswerWaitsOrSaysWhy() throws {
        let waiting = try panelView(.init(isLoading: true))
        #expect(waiting.body == .empty && waiting.isLoading && !waiting.canRetry)
        let failed = try panelView(.init(failure: .offline))
        #expect(failed.body == .message("Not reachable.") && failed.canRetry && failed.notes.isEmpty)
    }

    @Test func oldDataStaysAndSaysHowOldItIs() throws {
        let result = try panelResult(one)
        let refreshing = try panelView(.init(result: result, isLoading: true))
        #expect(refreshing.isLoading && refreshing.notes.isEmpty)
        let failed = try panelView(.init(result: result, failure: .offline))
        #expect(failed.body == refreshing.body && failed.canRetry)
        #expect(failed.notes == ["Data from 12:20. Not reachable."])
    }

    /// Asking again changes nothing for the first two.
    @Test(arguments: [("starrocks_required", false), ("forbidden", false), ("query_failed", true)])
    func anErrorOfTheServerIsShownInItsWords(code: String, canRetry: Bool) throws {
        let result = try panelResult(error: #"{"code":"\#(code)","message":"Flows need StarRocks."}"#)
        let view = try panelView(.init(result: result))
        #expect(view.body == .message("Flows need StarRocks.") && view.canRetry == canRetry)
    }

    @Test func aKindFromTheFutureIsNamed() throws {
        let text = "This app cannot show a panel of the type \"sankey\" yet."
        #expect(try panelBody(#"{"kind":"sankey"}"#) == .unsupported(text))
        #expect(try panelBody("null") == .message("No data"))
    }

    @Test(arguments: [
        #"{"kind":"series","style":"line","unit":null,"series":[],"truncated":T}"#,
        #"{"kind":"categories","unit":null,"items":[],"truncated":T}"#,
        #"{"kind":"status_list","items":[],"truncated":T}"#,
        #"{"kind":"table","columns":[],"rows":[],"truncated":T}"#,
        #"{"kind":"pivot","row_label":"","columns":[],"rows":[],"truncated":T}"#,
    ])
    func aCutPanelSaysSo(data: String) throws {
        for (isCut, notes) in [("true", ["Only a part of the data is shown."]), ("false", [])] {
            let result = try panelResult(data.replacing("T", with: isCut))
            #expect(try panelView(.init(result: result)).notes == notes)
        }
    }

    @Test(arguments: [
        ("12", "12", #""Mbps""#, "12 Mbps"), ("75", "75", #""%""#, "75%"), ("12", "12", "null", "12"),
        ("null", "No data", #""%""#, "No data"), ("75", "75%", #""%""#, "75%"), ("12", "12 ms", #""ms""#, "12 ms"),
    ])
    func aValueHasItsUnitOnce(value: String, text: String, unit: String, shown: String) throws {
        let data = #"{"kind":"value","value":\#(value),"text":"\#(text)","unit":\#(unit),"trend":null}"#
        #expect(try figure(data).text == shown)
    }

    @Test func aGaugeSaysWhereItIsBetweenItsEnds() throws {
        func gauge(_ value: String, _ text: String) throws -> PanelView.Figure {
            try figure(
                #"{"kind":"gauge","value":\#(value),"min":50,"max":100,"text":"\#(text)","unit":"%","label":"CPU"}"#)
        }
        let shown = try gauge("75", "75")
        #expect(shown.detail == "50% to 100%" && shown.meter?.filled == 0.5)
        #expect(shown.meter?.description == "Gauge at 75%, from 50% to 100%.")
        #expect(try gauge("null", "No data").meter == nil)
    }

    /// The ends of a gauge can be as far apart as a number allows.
    @Test(arguments: [("0", 0.5), ("1.7e308", 1.0), ("-1.7e308", 0.0)])
    func aGaugeBetweenTheLargestNumbersIsFilled(value: String, filled: Double) throws {
        let shown = try figure(
            #"{"kind":"gauge","value":\#(value),"min":-1.7e308,"max":1.7e308,"text":"\#(value)","unit":null}"#)
        #expect(shown.meter?.filled == filled)
    }

    @Test func availabilityCountsWhatIsThere() throws {
        let shown = try figure(
            #"{"kind":"availability","ratio":0.75,"available":9,"total":12,"text":"75%","severity":"critical"}"#)
        #expect(shown.detail == "9 of 12" && shown.status == .critical && shown.meter?.filled == 0.75)
        #expect(shown.meter?.description == "Availability 75%, from 0% to 100%.")
        let unknown = try figure(#"{"kind":"availability","text":"No data"}"#)
        #expect(unknown.meter == nil && unknown.detail == nil)
    }

    /// The percentage comes from other values, so the trend does not have the unit.
    @Test(arguments: [
        #""kind":"gauge","value":76,"min":0,"max":100,"unit":"%""#, #""kind":"availability","ratio":0.76"#,
    ])
    func aPercentageHasATrendOfItsValues(data: String) throws {
        func trend(_ points: String) throws -> LineChart? {
            try figure(#"{\#(data),"text":"76","trend":\#(points)}"#).trend
        }
        let points = #"[["2026-06-11T12:00:00Z",700],["2026-06-12T12:00:00Z",760]]"#
        let value = try figure(#"{"kind":"value","value":760,"text":"760","trend":\#(points)}"#)
        #expect(try trend(points) == value.trend && value.trend != nil)
        #expect(try trend("null") == nil)
    }

    /// Bars below zero go to the other side.
    @Test(
        arguments: [
            (["80", "20", "null"], [[0, 1], [0, 0.25], nil]), (["-10", "30"], [[0, 0.25], [0.25, 1]]),
            (["0"], [[0, 0]]),
            (["-1.7e308", "1.7e308"], [[0, 0.5], [0.5, 1]]),
            // The smallest number above zero still fills its bar.
            (["5e-324"], [[0, 1]]),
        ] as [([String], [[Double]?])])
    func barsStartAtZero(values: [String], bars: [[Double]?]) throws {
        let items = values.map { #"{"label":"SITE01","value":\#($0),"text":"\#($0)","severity":null}"# }
        let rows = try rows(
            #"{"kind":"categories","unit":"%","items":[\#(items.joined(separator: ","))],"truncated":false}"#)
        #expect(rows.map { row in row.bar.map { [$0.start, $0.end] } } == bars)
    }

    @Test func aScreenReaderSaysWhatTheBarsShow() throws {
        let items = ["8000000", "2.5"].map { #"{"label":"SITE01","value":\#($0),"text":"\#($0)"}"# }
        let data = #"{"kind":"categories","unit":"bps","items":[\#(items.joined(separator: ","))],"truncated":false}"#
        guard case .rows(_, let description) = try panelBody(data) else { return #expect(Bool(false)) }
        #expect(description == "Bar chart. Lowest 2.5 bps, highest 8M bps.")
    }

    @Test func aTableRowShowsItsFirstColumnsAndKeepsTheOthers() throws {
        let columns = [("Name", "string"), ("Up", "boolean"), ("Seen", "datetime"), ("Tags", "object")]
        let cells = [#""host01.example.com""#, "false", #""2026-05-04T22:30:00Z""#, #"{"b":[1.5,null],"a":"x/y"}"#]
        func table(_ count: Int, rows: Int = 1) -> String {
            let heads = columns.prefix(count).map { #"{"key":"k","label":"\#($0.0)","type":"\#($0.1)"}"# }
            let row = "[\(cells.prefix(count).joined(separator: ","))]"
            return """
                {"kind":"table","columns":[\(heads.joined(separator: ","))],"truncated":false,
                 "rows":[\(Array(repeating: row, count: rows).joined(separator: ","))]}
                """
        }
        let row = try #require(try rows(table(4)).first)
        #expect(row.title == "host01.example.com")
        // At the place of the device, where it is the next day.
        #expect(row.detail == "Up: No, Seen: 5. Mai 2026, 0:30" || row.detail == "Up: No, Seen: 5. Mai 2026, 00:30")
        #expect(row.fields.count == 4 && row.fields.last?.value == #"{"a":"x/y","b":[1.5,null]}"#)
        #expect(try rows(table(3)).first?.fields == [])
        #expect(try panelBody(table(4, rows: 0)) == .message("No data"))
    }

    @Test func aPivotRowNamesItsColumns() throws {
        let data = """
            {"kind":"pivot","row_label":"Site","columns":["up","down"],"truncated":false,
             "rows":[{"label":"SITE01","cells":[40.0,null]}]}
            """
        let row = try #require(try rows(data).first)
        #expect(row.title == "SITE01" && row.detail == "up: 40, down: -")
    }

    @Test func aStatusHasItsWords() throws {
        let item = #"{"label":"host01.example.com","status":"critical","status_text":"Down","detail":"SITE01"}"#
        let row = try #require(try rows(#"{"kind":"status_list","items":[\#(item)],"truncated":false}"#).first)
        #expect(row.status == .critical && row.value == "Down" && row.detail == "SITE01")
    }
}

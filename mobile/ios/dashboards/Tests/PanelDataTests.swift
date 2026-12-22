import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@Suite struct PanelDataTests {
    private func data(_ name: String) throws -> PanelData {
        let result = try PanelResult(document: example(name))
        #expect(result.error == nil)
        return try #require(result.data)
    }

    @Test func aValueCanHaveATrendWithGaps() throws {
        #expect(try PanelResult(document: example("panel_value")).generatedAt == time(3, 4, 5.25))
        guard case .value(let value) = try data("panel_value") else { return #expect(Bool(false)) }
        #expect(value.value == 12.5 && value.text == "12.5 ms" && value.unit == "ms" && value.label == "Latency")
        #expect(value.severity == .warning)
        #expect(value.trend?.map(\.time) == [time(3, 0), time(3, 1, 0.5)])
        #expect(value.trend?.map(\.value) == [10, nil])
    }

    @Test func aGaugeKnowsHowFullItIs() throws {
        guard case .gauge(let gauge) = try data("panel_gauge") else { return #expect(Bool(false)) }
        #expect(gauge.text == "71%" && gauge.unit == "%" && gauge.label == nil)
        #expect(gauge.severity == .unknown)
        #expect(gauge.fraction == 0.71)
    }

    @Test(arguments: [
        ("5", "0", "10", 0.5), ("-5", "0", "10", 0), ("50", "0", "10", 1), ("15", "10", "20", 0.5),
        ("null", "0", "10", nil), ("5", "10", "10", nil), ("5", "10", "0", nil), ("1e308", "-1e308", "1e308", nil),
    ])
    func aGaugeStaysInItsRange(value: String, min: String, max: String, fraction: Double?) throws {
        let document = """
            {"panel_id":"p","generated_at":"2027-01-02T00:00:00Z","error":null,"data":{"kind":"gauge",
             "value":\(value),"min":\(min),"max":\(max),"text":"","unit":null,"label":null,"severity":null}}
            """
        guard case .gauge(let gauge) = try PanelResult(document: Data(document.utf8)).data else {
            return #expect(Bool(false))
        }
        #expect(gauge.fraction == fraction)
    }

    @Test func availability() throws {
        guard case .availability(let shown) = try data("panel_availability") else { return #expect(Bool(false)) }
        #expect(shown.ratio == 0.75 && shown.available == 3 && shown.total == 4 && shown.text == "75%")
        #expect(shown.label == "Hosts" && shown.severity == .critical)
    }

    @Test func series() throws {
        guard case .series(let shown) = try data("panel_series") else { return #expect(Bool(false)) }
        #expect(shown.style == .area && shown.unit == nil && shown.truncated)
        #expect(shown.series.map(\.name) == ["host01", "host02"])
        #expect(shown.series.map { $0.points.map(\.value) } == [[1.5], []])
    }

    @Test func categories() throws {
        guard case .categories(let shown) = try data("panel_categories") else { return #expect(Bool(false)) }
        #expect(shown.unit == "hosts" && !shown.truncated)
        #expect(shown.items.map(\.label) == ["up", "down"])
        #expect(shown.items.map(\.value) == [3, nil])
        #expect(shown.items.map(\.text) == ["3", "-"])
        #expect(shown.items.map(\.severity) == [.ok, nil])
    }

    @Test func statusList() throws {
        guard case .statusList(let shown) = try data("panel_status_list") else { return #expect(Bool(false)) }
        #expect(shown.items.map(\.label) == ["host01", "host02"])
        #expect(shown.items.map(\.status) == [.unknown, nil])
        #expect(shown.items.map(\.statusText) == ["No data", "Up"])
        #expect(shown.items.map(\.detail) == ["192.0.2.10", nil])
    }

    @Test func aTableHasACellForEachColumn() throws {
        guard case .table(let table) = try data("panel_table") else { return #expect(Bool(false)) }
        #expect(table.columns.map(\.key) == ["host", "count"])
        #expect(table.columns.map(\.label) == ["Host", "Count"])
        #expect(table.columns.map(\.type) == [.string, .string])
        #expect(
            table.rows == [
                [.string("host01"), .integer(9_007_199_254_740_993)], [.string("host02"), .number(0.5)],
                [.string(#"{"a":1}"#), .null],
            ])
    }

    @Test func aPivotHasACellForEachColumn() throws {
        guard case .pivot(let pivot) = try data("panel_pivot") else { return #expect(Bool(false)) }
        #expect(pivot.rowLabel == "Host" && pivot.columns == ["up", "down"])
        #expect(pivot.rows.map(\.label) == ["host01"])
        #expect(pivot.rows.map(\.cells) == [[.integer(1), .null]])
    }

    @Test func aNewerKindKeepsItsName() throws {
        #expect(try data("panel_unsupported") == .unsupported(kind: "added_later"))
    }

    @Test(arguments: [
        ("forbidden", PanelError.Code.forbidden), ("starrocks_required", .starrocksRequired),
        ("query_failed", .queryFailed), ("added_later", .queryFailed),
    ])
    func aFailedQueryIsAnAnswer(code: String, expected: PanelError.Code) throws {
        let text = String(decoding: try example("panel_error"), as: UTF8.self)
        let result = try PanelResult(document: Data(text.replacing("starrocks_required", with: code).utf8))
        #expect(result.data == nil)
        #expect(result.error?.code == expected)
        #expect(result.error?.message == "This panel needs StarRocks.")
    }
}

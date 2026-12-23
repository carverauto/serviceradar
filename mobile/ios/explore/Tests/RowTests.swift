import Foundation
import PropertyBased
import ServiceRadarCore
import ServiceRadarDashboards
import Synchronization
import Testing

@testable import ServiceRadarExplore

@Suite struct RowTests {
    /// Rows move to later pages while the user reads, so a page can bring back what an earlier one had.
    @Test func everyRowIsShownOnceHoweverThePagesRepeatIt() async throws {
        var repeated = 0
        let size = Gen.int(in: 0...5)
        await propertyCheck(count: 500, input: zip(size, size).array(of: 0...8), Gen.int(in: 1...7)) { pages, step in
            var (end, sent) = (0, [[Int]]())
            for (new, old) in pages {
                sent.append(Array(max(0, end - old)..<(end + new)))
                end += new
            }
            // Every so often a row does not say what it is about. It must never be taken for a repeated one.
            var unnamed = 0
            let results = sent.map { page in
                page.map { number -> SRQLRow in
                    guard number % 7 == step else { return ["id": .string("\(number)")] }
                    unnamed += 1
                    return ["message": .string("\(number)")]
                }
            }
            guard let answers = try? results.map({ try answer($0) }) else { return #expect(Bool(false)) }
            let rows = ExploreList.events.pages.rows(answers, context)
            #expect(rows.compactMap(\.key) == (0..<end).filter { $0 % 7 != step }.map { "\($0)" })
            #expect(rows.count { $0.key == nil } == unnamed)
            #expect(Set(rows.map(\.id)).count == rows.count)
            if sent.joined().count > end { repeated += 1 }
        }
        #expect(repeated > 0)
    }

    @Test func oneSpanCanHaveSeveralMetrics() throws {
        let span = JSONValue.string("0123456789abcdef")
        let rows: [SRQLRow] = [
            ["span_id": span, "metric_type": .string("http")], ["span_id": span, "metric_type": .string("grpc")],
            ["span_id": span, "metric_type": .string("http")],
        ]
        #expect(ExploreList.metrics.pages.rows([try answer(rows)], context).map(\.row.title) == ["http", "grpc"])
    }

    /// The makers of cameras have words of their own. The server compares them exactly, and so does the filter.
    @Test(arguments: [
        ("available", ["Available", "ok"]), ("online", ["Available", "ok"]), ("active", ["Available", "ok"]),
        ("healthy", ["Available", "ok"]), ("unavailable", ["Unavailable", "critical"]),
        ("degraded", ["Degraded", "warning"]), ("missing", ["Missing", "warning"]), ("ONLINE", ["ONLINE", "unknown"]),
        ("offline", ["offline", "unknown"]), (nil, ["Unknown", "unknown"]),
    ])
    func aCameraIsAvailableUnderEachOfItsNames(state: String?, expected: [String]) throws {
        let camera: SRQLRow = [
            "id": .string("camera-1"), "display_name": .string("Gate"),
            "availability_status": state.map(JSONValue.string) ?? .null,
        ]
        let row = try #require(RowPages.cameras.rows([try answer([camera])], context).first?.row)
        #expect(words(row) == ["Gate"] + expected)
    }

    /// A list can have 10,000 rows, and the screen is built again with every page.
    @Test func onlyTheRowsThatAreSeenAreWritten() {
        let written = Mutex(0)
        let pages = RowPages(
            key: { $0.text("id") },
            view: { row, _ in
                written.withLock { $0 += 1 }
                return RowView(row.text("id"), [])
            })
        let rows = pages.rows((0..<1000).map { ["id": .integer($0)] }, context)
        #expect(rows.count == 1000 && rows[7].row.title == "7")
        #expect(written.withLock { $0 } == 1)
    }

    @Test(
        arguments: [
            ("Error", 9, "ERROR", .critical), ("SEVERITY_NUMBER_WARN2", nil, "WARN", .warning),
            ("ERROR3", nil, "ERROR", .critical), (" info ", nil, "INFO", nil),
            (nil, 24, "FATAL", .critical),
            ("", 13, "WARN", .warning), (nil, 8, "DEBUG", nil), ("notice", nil, "NOTICE", nil),
            (nil, 0, "Unknown", .unknown),
            (nil, nil, "Unknown", .unknown),
        ] as [(String?, Int64?, String, Severity?)])
    func theSeverityOfALogIsReadFromItsTextFirst(text: String?, number: Int64?, word: String, severity: Severity?) {
        let row: SRQLRow = [
            "severity_text": text.map(JSONValue.string) ?? .null,
            "severity_number": number.map(JSONValue.integer) ?? .null,
        ]
        #expect(Mark.log(row) == Mark(severity, word))
    }

    @Test func aSwitchedOffInterfaceIsNotAFault() {
        func words(_ operation: Int64, _ administration: Int64) -> (String?, Severity?) {
            let row: SRQLRow = ["if_oper_status": .integer(operation), "if_admin_status": .integer(administration)]
            let view = InterfaceView(row, context).summary
            return (view.value, view.status)
        }
        #expect(words(2, 1) == ("Down", .critical) && words(2, 2) == ("Disabled", nil))
    }

    @Test func aDeviceThatIsGoneSaysSo() {
        func note(_ row: SRQLRow) -> String? { DeviceView(row, uid: "d1", context).note }
        #expect(note(["deleted_at": .string("2026-06-12T11:00:00Z")]) == "This device was deleted.")
        #expect(note(["is_active": .bool(false)]) == "This device is out of service.")
        #expect(note(["is_active": .null]) == nil)
    }

    /// Some counters exist only in a short form, and others only on servers.
    @Test func trafficIsDrawnFromTheBestCounters() throws {
        func chart(_ values: KeyValuePairs<String, Int64>) -> LineChart? {
            let rows = values.map { name, value -> SRQLRow in
                ["timestamp": .string("2026-06-12T11:45:00Z"), "series": .string(name), "value": .integer(value)]
            }
            return TrafficChart.chart(rows, context.formats)
        }
        let best = try #require(chart(["ifHCInOctets": 250_000, "network.bytes_sent": 125_000]))
        #expect(
            best
                == chart([
                    "network.bytes_recv": 1, "ifInOctets": 2, "ifHCInOctets": 250_000, "network.bytes_sent": 125_000,
                ]))
        #expect(best != chart(["ifInOctets": 1, "network.bytes_sent": 125_000]))
        #expect(chart(["other": 1]) == nil && chart([:]) == nil)
    }

    @Test func aResultShowsObjectsByTheirFieldsAndBucketsAsAChart() throws {
        let rows: [SRQLRow] = [
            ["payload": .object(["b": .integer(2), "a": .string("x"), "c": .null, "d": .bool(true)])]
        ]
        let page = try answer(rows)
        let view = ResultView([page], text: "in:camera_sources", context)
        #expect(view.rows.map { $0.row.fields.map(\.label) } == [["a", "b", "c", "d"]] && view.chart == nil)

        let point: SRQLRow = ["timestamp": .string("2026-06-12T11:45:00Z"), "value": .string("1.5"), "series": .null]
        let series = try answer([point, point])
        #expect(ResultView([series], text: "in:logs bucket:5m", context).chart != nil)
        #expect(ResultView([series], text: "in:logs", context).chart == nil)
        // Equal rows of a result are different rows.
        #expect(ResultView([series], text: "in:logs", context).rows.count == 2)
    }

    /// Times in nanoseconds are too long for a `Double`, and the spans of a fast trace are very short.
    @Test func theSpansOfAVeryShortTraceStandWhereTheyRan() {
        let start: Int64 = 1_781_265_600_000_000_001
        func span(_ from: Int64, _ to: Int64) -> SRQLRow {
            ["start_time_unix_nano": .integer(start + from), "end_time_unix_nano": .integer(start + to)]
        }
        let trace = TraceView(summary: nil, spans: [span(0, 100), span(50, 100)], hasMore: false, context)
        #expect(trace.spans.map(\.bar) == [.init(start: 0, end: 1), .init(start: 0.5, end: 1)])
    }

    /// The rows come from many sources, and a link must lead where it says.
    @Test func anIDCannotLeadToAnotherPage() {
        for id in ["../settings", "a/b", "a?b=c", "", "."] {
            let row: SRQLRow = ["id": .string(id)]
            #expect(ExploreList.logs.record(row, context).webPath == nil, "\(id)")
            #expect(ExploreList.events.record(row, context).webPath == nil, "\(id)")
            #expect(Alert(row).details(context).webPath == nil, "\(id)")
            #expect(RowPages.cameras.rows([row], context).first.flatMap(cameraPath) == nil, "\(id)")
        }
        #expect(DeviceView([:], uid: "../settings", context).webPath as String? == nil)
        #expect(DeviceView([:], uid: "sr:1", context).webPath as String? == "/devices/sr:1")
    }

    @Test func detailsLeaveOutWhatIsEmpty() {
        let event: SRQLRow = [
            "id": .string("e-1"), "actor": .object([:]), "observables": .array([]),
            "device": .object(["uid": .string("d1")]),
        ]
        let fields = ExploreList.events.record(event, context).fields
        #expect(fields.map(\.label) == ["Severity", "Device", "Event ID"])
    }

    @Test func aLongTextSaysThatThereIsMore() {
        let text = String(repeating: "e\u{301}", count: LongText.limit)
        #expect(LongText(text).isComplete && LongText(text).start == text)
        #expect(!LongText(text + ".").isComplete && LongText(text + ".").start == text)
    }
}

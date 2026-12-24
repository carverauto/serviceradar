import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

/// The queries and answers that the server and both apps share.
@Suite struct ContractTests {
    private struct Example: Decodable {
        struct Scope: Decodable {
            let key: String
            let values: [String]
        }

        let id: String
        let list: String?
        let choices: [String: String]
        let search: String?
        let scope: Scope?
        let time: String?
        let text: String
    }

    private static func examples() throws -> [Example] {
        try JSONDecoder().decode([Example].self, from: contract("queries"))
    }

    /// The server parses and runs each of these texts, so writing them exactly proves the query.
    @Test func everyListWritesItsQueries() throws {
        var unused = Set(
            ExploreList.allCases.flatMap { list in
                list.groups.flatMap { group in group.choices.map { "\(list) \(group.title) \($0.title)" } }
            })
        for example in try Self.examples() {
            guard let word = example.list else { continue }
            let list = try #require(ExploreList(rawValue: word), "\(example.id)")
            var query = ExploreQuery(list, scope: example.scope.map { .init($0.key, $0.values) })
            for group in list.groups { query.choose(example.choices[group.title], in: group.title) }
            for (group, choice) in example.choices { unused.remove("\(list) \(group) \(choice)") }
            if let time = example.time { query.setTime(try #require(TimeRange(rawValue: time))) }
            let isSearched = query.setSearch(example.search ?? "")
            #expect(isSearched, "\(example.id)")
            #expect(query.text == example.text, "\(example.id)")
            #expect(ExploreQuery.read(list, example.text) == query, "\(example.id)")
            #expect(ExploreList.of(example.text) == list, "\(example.id)")
        }
        #expect(unused == [], "no example has these chips")
    }

    @Test func theDetailsWriteTheirQueries() throws {
        let device = "sr:00000000-0000-4000-8000-0000000000d1"
        let trace = "0123456789abcdef0123456789abcdef"
        var expected = [
            "device": PartQuery.device(device), "device_availability": .availability(of: device),
            "device_open_alerts": .openAlerts(of: device), "device_interfaces": .interfaces(of: device),
            "device_cameras": .cameras(of: device),
            "interface_traffic_last_24h": .traffic(ofInterface: 3, of: device, .last24Hours),
            "device_memory_last_24h": .usage(.memory, of: device, .last24Hours),
            "device_disk_last_24h": .usage(.disk, of: device, .last24Hours),
            // The row that led to the trace was written at noon.
            "trace_summary": .trace(trace, at: context.now), "trace_summary_without_time": .trace(trace, at: nil),
            "trace_spans": .spans(of: trace, near: ["timestamp": .string("2026-06-12T12:00:00.000000Z")], at: nil),
            "trace_spans_without_summary": .spans(of: trace, near: nil, at: context.now),
            "trace_spans_without_time": .spans(of: trace, near: nil, at: nil),
            "alert": .alert("00000000-0000-4000-8000-0000000000e1"),
        ].mapValues(\.text)
        for time in TimeRange.allCases {
            expected["device_cpu_\(time.rawValue)"] = PartQuery.usage(.cpu, of: device, time).text
        }
        expected["logs_of_old_trace"] = logsOfTrace(age: 45)
        let examples = try Self.examples().filter { $0.list == nil }.map { ($0.id, $0.text) }
        #expect(Dictionary(uniqueKeysWithValues: examples) == expected)
    }

    /// The logs of a trace of noon, when the user asks so many days later.
    private func logsOfTrace(age: Double) -> String {
        logsQuery(
            ofTrace: "0123456789abcdef0123456789abcdef", near: nil, at: context.now,
            now: context.now.addingTimeInterval(age * 86400))
    }

    @Test func aTraceLeadsToItsOwnLogs() throws {
        let examples = Dictionary(uniqueKeysWithValues: try Self.examples().map { ($0.id, $0.text) })
        #expect(logsOfTrace(age: 5) == examples["logs_of_trace"])
        #expect(logsOfTrace(age: 20) == examples["logs_of_older_trace"])
    }

    @Test func aDeviceLeadsToItsOwnRows() throws {
        let rows = try SRQLResult(document: contract("query_devices")).rows
        let device = "sr:00000000-0000-4000-8000-0000000000d1"
        let examples = Dictionary(uniqueKeysWithValues: try Self.examples().map { ($0.id, $0.text) })
        for list in [ExploreList.logs, .events, .flows] {
            let query = ExploreQuery(list, scope: .device(device, row: rows[0], in: list))
            #expect(query.text == examples["\(list)_of_device"])
            #expect(query.scope?.label == "Device: \(device)")
        }
        #expect(ExploreQuery.Scope.device(device, row: nil, in: .traces) == nil)
    }

    /// The first row of each file has every value, and the second one almost none.
    @Test(
        arguments: [
            (
                .devices,
                [
                    ["host01.example.com", "192.0.2.10, Switch, Example Corp", "Available", "ok"],
                    ["192.0.2.11", "Unknown", "unknown"],
                ]
            ),
            (
                .alerts,
                [
                    [
                        "CPU usage is high on host01.example.com",
                        "\(at("2026-06-12T11:40:00Z")), Snoozed until \(at("2026-06-12T13:00:00Z"))", "Critical",
                        "critical",
                    ], ["Service check failed", "\(at("2026-06-12T10:05:00Z")), Pending", "Warning", "warning"],
                ]
            ),
            (
                .logs,
                [
                    ["connection refused", "\(at("2026-06-12T11:59:58Z")), checkout-api", "ERROR", "critical"],
                    ["-", at("2026-06-12T11:59:57Z"), "Unknown", "unknown"],
                ]
            ),
            (
                .events,
                [
                    ["Failed login for operator", "\(at("2026-06-12T11:55:00Z")), sshd", "High", "critical"],
                    ["-", at("2026-06-12T11:50:00Z"), "Unknown", "unknown"],
                ]
            ),
            (
                .traces,
                [
                    ["POST /checkout", "\(at("2026-06-12T11:59:00Z")), checkout-api, 1.25 s", "1 error", "critical"],
                    ["fedcba9876543210fedcba9876543210", at("2026-06-12T11:58:00Z"), "1 span"],
                ]
            ),
            (
                .metrics,
                [
                    ["POST /checkout", "\(at("2026-06-12T11:59:00Z")), checkout-api", "1.25 s", "warning"],
                    ["span", at("2026-06-12T11:58:00Z")],
                ]
            ),
            (
                .flows,
                [
                    [
                        "192.0.2.10:51514 to [2001:db8::1]:443", "\(at("2026-06-12T11:59:00Z")), TCP, https", "1.25 MB",
                    ], ["- to -", at("2026-06-12T11:58:00Z"), "0 bytes"],
                ]
            ),
        ] as [(ExploreList, [[String]])])
    func aRowSaysWhatThereIs(list: ExploreList, rows: [[String]]) throws {
        let page = try SRQLResult(document: contract("query_\(list.rawValue)"))
        #expect(list.pages.rows([page], context).map { words($0.row) } == rows)
    }

    @Test func theSectionsOfADeviceSayWhatThereIs() throws {
        let interfaces = try SRQLResult(document: contract("query_interfaces"))
        #expect(
            RowPages.interfaces.rows([interfaces], context).map { words($0.row) } == [
                ["eth0", "Uplink to SITE01 core, 10 Gbit/s", "Up", "ok"], ["ifindex:4", "Unknown", "unknown"],
            ])
        let fields = InterfaceView(interfaces.rows[0], context).fields
        #expect(fields.first { $0.label == "IP addresses" }?.value == "192.0.2.10, 2001:db8::10")
        #expect(InterfaceView.index(interfaces.rows[0]) == 3 && InterfaceView.index(interfaces.rows[1]) == nil)

        let cameras = RowPages.cameras.rows([try SRQLResult(document: contract("query_cameras"))], context)
        #expect(
            cameras.map { words($0.row) } == [
                ["SITE01 entrance", "Example Corp", "Available", "ok"], ["Example Corp", "Unknown", "unknown"],
            ])
        #expect(cameraPath(cameras[0]) == "/cameras/00000000-0000-4000-8000-0000000000c1")

        let device = DeviceView(try SRQLResult(document: contract("query_devices")).rows[0], uid: "d1", context)
        #expect(device.note == nil && device.state.title == "Since \(at("2026-06-10T09:15:00Z"))")
        let values = Dictionary(uniqueKeysWithValues: device.fields.map { ($0.label, $0.value) })
        #expect(values["Operating system"] == "Example OS 2.1" && values["Serial number"] == "EXAMPLE-0001")
        #expect(values["Found by"] == "mapper, sweep")
    }

    @Test func aTraceShowsWhenItsSpansRan() throws {
        let summary = try SRQLResult(document: contract("query_traces")).rows[0]
        let spans = try SRQLResult(document: contract("query_spans")).rows
        let trace = TraceView(summary: summary, spans: spans, hasMore: true, context)
        #expect(
            trace.spans.map(words) == [
                ["POST /checkout", "checkout-api, 1.25 s", "Error", "critical"], ["1123456789abcdef"],
            ])
        #expect(trace.spans[0].bar == .init(start: 0, end: 1) && trace.spans[1].bar == nil)
        #expect(trace.note == "Showing the first 2 spans.")
    }

    @Test func trafficIsInBitsPerSecond() throws {
        let rows = try SRQLResult(document: contract("query_series")).rows
        let chart = try #require(TrafficChart.chart(rows, context.formats))
        // 125000.5 bytes are a million bits.
        #expect(chart.lines.map(\.name) == ["In", "Out"] && chart.lines[0].latest == "1 Mbit/s")
    }

    @Test func aRecordLeadsToItsTraceAndItsDevice() throws {
        func record(_ list: ExploreList) throws -> RecordView {
            list.record(try SRQLResult(document: contract("query_\(list.rawValue)")).rows[0], context)
        }
        let log = try record(.logs)
        #expect(log.traceID == "0123456789abcdef0123456789abcdef" && log.webPath?.hasPrefix("/logs/") == true)
        // The whole text, of which the list shows one line.
        #expect(log.fields.first?.value == "connection refused\nwhile calling 192.0.2.20:8443")
        // The trace is looked for around this time.
        #expect(log.time == Date(serverText: "2026-06-12T11:59:58.123456Z"))
        let event = try record(.events)
        #expect(event.time == Date(serverText: "2026-06-12T11:55:00Z"))
        #expect(event.fields.first { $0.label == "Source endpoint" }?.value == #"{"ip":"198.51.100.7","port":51514}"#)
        let flow = try record(.flows)
        #expect(flow.deviceUID == "sr:00000000-0000-4000-8000-0000000000d1" && flow.webPath == nil)
        let zeros = ExploreList.logs.record(["trace_id": .string(String(repeating: "0", count: 32))], context)
        #expect(zeros.traceID == nil)
    }
}

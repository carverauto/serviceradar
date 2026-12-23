import Foundation
import PropertyBased
import ServiceRadarDashboards
import Testing

@Suite struct LineChartTests {
    private typealias Points = [(second: Int, value: Double?)]

    private func chart(_ lines: [(name: String, points: Points)], isArea: Bool = false, unit: String = "") throws
        -> LineChart?
    {
        let series = lines.map { line in
            let points = line.points.map { second, value in
                let time = Date(timeIntervalSince1970: 1_777_888_800 + Double(second)).formatted(.iso8601)
                return #"["\#(time)",\#(value.map { "\($0)" } ?? "null")]"#
            }
            return #"{"name":"\#(line.name)","points":[\#(points.joined(separator: ","))]}"#
        }
        let body = try panelBody(
            """
            {"kind":"series","style":"\(isArea ? "area" : "line")","unit":"\(unit)","truncated":false,
             "series":[\(series.joined(separator: ","))]}
            """)
        guard case .chart(let chart) = body else {
            #expect(body == .message("No data"))
            return nil
        }
        return chart
    }

    /// One line with a value each minute.
    private func line(_ values: Double?..., name: String = "") -> (name: String, points: Points) {
        (name, values.enumerated().map { ($0.offset * 60, $0.element) })
    }

    /// Whatever a query returns, it is drawn within the chart.
    @Test func everyValueIsOnTheChart() async {
        let scales = [1e6, 1e-6, .greatestFiniteMagnitude]
        let value = zip(Gen.double(in: -1...1), Gen.int(in: 0...2)).map { $0 * scales[$1] }
        let points = zip(Gen.int(in: 0...10_000_000), value, Gen.int(in: 0...4)).array(of: 0...30)
        await propertyCheck(count: 200, input: points.array(of: 0...4), Gen.bool) { all, isArea in
            // One point in five is a gap.
            let lines = all.map { ("", $0.map { ($0.0, $0.2 == 0 ? nil : $0.1) }) } as [(name: String, points: Points)]
            let values = lines.flatMap { $0.points.compactMap(\.value) }
            let chart = try self.chart(lines, isArea: isArea)
            #expect((chart == nil) == values.isEmpty)
            guard let chart else { return }

            let spots = chart.lines.flatMap { $0.parts.joined() }
            #expect(spots.count == values.count)
            #expect(spots.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) })
            // A larger value is never drawn lower.
            let heights = Swift.zip(values, spots).sorted { $0.0 < $1.0 }.map(\.1.y)
            #expect(Swift.zip(heights, heights.dropFirst()).allSatisfy { $0 <= $1 })
            let ticks = chart.ticks.map(\.y)
            #expect(ticks.first == 0 && ticks.last == 1 && (2...5).contains(ticks.count))
            #expect(Swift.zip(ticks, ticks.dropFirst()).allSatisfy { $0 < $1 })
        }
    }

    @Test func theAxisHasRoundNumbers() throws {
        func ticks(_ values: Double..., isArea: Bool = false) throws -> [String]? {
            try chart([("", values.enumerated().map { ($0.offset, $0.element) })], isArea: isArea)?.ticks.map(\.text)
        }
        #expect(try ticks(91, 97) == ["90", "92", "94", "96", "98"])
        // A filled area shows how much there is, so it starts at zero.
        #expect(try ticks(91, 97, isArea: true) == ["0", "50", "100"])
        #expect(try ticks(42, 42) == ["0", "20", "40", "60"])
        #expect(try ticks(0) == ["0", "0.5", "1"])
        #expect(try ticks(0, 25e6) == ["0", "10M", "20M", "30M"])
        #expect(try ticks(-7, 18) == ["-10", "0", "10", "20"])
    }

    @Test(arguments: [
        (81.254, "81.25"), (12345, "12.35K"), (9999.6, "10K"), (999_960, "1M"), (0.0305, "0.0305"), (-1500, "-1500"),
        (2e15, "2E+15"), (1.2e-8, "1.2E-8"), (0.00001, "0.00001"),
    ])
    func aNumberHasFourDigits(value: Double, text: String) throws {
        #expect(try chart([line(value)])?.lines.first?.latest == text)
    }

    @Test func aGapInterruptsTheLine() throws {
        let parts = try #require(try chart([line(1, 2, nil, nil, 3, nil, 1, 2)])?.lines.first?.parts)
        #expect(parts.map(\.count) == [2, 1, 2])
        #expect(parts.first?.first?.x == 0 && parts.last?.last?.x == 1)
        #expect(try chart([line(nil, nil)]) == nil)
    }

    /// Lines that the app puts together itself can hold any number.
    @Test func aValueThatIsNoNumberIsAGap() throws {
        let points = ([1, .nan, 3, .infinity] as [Double]).enumerated().map {
            SeriesPoint(time: Date(timeIntervalSince1970: 1_777_888_800 + Double($0.offset * 60)), value: $0.element)
        }
        let chart = try #require(LineChart(lines: [(name: "in", points: points)], unit: nil, berlin))
        #expect(chart.lines.first?.parts.map(\.count) == [1, 1])
        #expect(chart.description.hasSuffix("in: latest 3, lowest 1, highest 3."))
    }

    @Test func aColorIsNeverUsedTwice() throws {
        let lines = try chart((0..<8).map { line(1, name: "line \($0)") })?.lines
        #expect(lines?.map(\.color) == [0, 1, 2, 3, 4, 5, nil, nil])
    }

    @Test func aScreenReaderSaysWhatTheChartShows() throws {
        let lines = [line(64, 81.25, nil, name: "in"), line(nil, nil, nil, name: "out")]
        let chart = try #require(try chart(lines, unit: "Mbps"))
        #expect(
            chart.description == "Line chart from 12:00 to 12:02. in: latest 81.25 Mbps, lowest 64 Mbps, "
                + "highest 81.25 Mbps. out: No data.")
        #expect(chart.lines.map(\.latest) == ["81.25 Mbps", "No data"])
        let overDays = try #require(try self.chart([("", [(0, 1), (200_000, 2)])]))
        #expect(overDays.start == "4. Mai 2026" && overDays.end == "6. Mai 2026")
    }
}

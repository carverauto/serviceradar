import Foundation
import ServiceRadarDrawing
import Testing

private let now = Date(timeIntervalSince1970: 1_768_478_400)

private func samples(_ values: [Double?], every step: TimeInterval) -> [Sample] {
    values.enumerated().map { Sample(at: now - Double(values.count - 1 - $0) * step, value: $1) }
}

private func chart(_ values: [Double?], whole: Double? = nil) -> ValueChart? {
    let window = TimeWindow(start: now - 3600, now: now)
    return ValueChart(samples(values, every: 60), in: window, bucket: 60, whole: whole)
}

@Suite struct ValueChartTests {
    @Test(
        arguments: [
            ([2.4], nil, [1, 2]), ([10.2], nil, [5, 10]), ([0], nil, [0.5, 1]), ([51.5], 100, [50, 100]),
            ([5], 100, [2, 4]), ([49], 100, [20, 40]), ([240_000], nil, [100_000, 200_000]),
        ] as [([Double], Double?, [Double])])
    func hasOneToThreeRoundLinesInItsHeight(values: [Double], whole: Double?, lines: [Double]) throws {
        let chart = try #require(chart(values, whole: whole))
        #expect(zip(chart.grid, lines).allSatisfy { abs($0.value - $1) < 1e-9 } && chart.grid.count == lines.count)
        #expect(chart.grid.allSatisfy { (0..<1).contains($0.place) })
    }

    @Test func missingValuesDivideTheLine() throws {
        #expect(try #require(chart([1, 2, nil, nil, 2, 1])).line.runs.map(\.places.count) == [2, 2])
        #expect(try #require(chart([1, 2, 2])).line.runs.count == 1)
        #expect(chart([nil]) == nil && chart([]) == nil)
        // The server leaves out a time without a value.
        let window = TimeWindow(start: now - 3600, now: now)
        let far = [Sample(at: now - 720, value: 1), Sample(at: now - 660, value: 1)] + samples([1, 1], every: 60)
        #expect(try #require(ValueChart(far, in: window, bucket: 60)).line.runs.count == 2)
    }

    @Test func aChosenValueIsOnItsLine() throws {
        let chart = try #require(chart([1, 4, 2]))
        let places = chart.line.runs[0].places
        #expect(chart.place(Sample(at: now - 60, value: 4)) == places[1])
    }
}

/// Some checks run less often than once in a bucket.
@Test func aLineGoesOnBetweenSeldomSamples() throws {
    let window = TimeWindow(start: now - 36_000, now: now)
    let hourly = samples([1, 2, 3, 2, 1], every: 3600)
    #expect(try #require(ValueChart(hourly, in: window, bucket: 900)).line.runs.count == 1)
    let broken = hourly + [Sample(at: now - 28_800, value: 2)]
    #expect(try #require(ValueChart(broken, in: window, bucket: 900)).line.runs.count == 2)
}

@Test func theLastReplyIsTheLastValueThatIsKnown() throws {
    let window = TimeWindow(start: now - 1800, now: now)
    let replies = try #require(LastReplies(samples([2, 2.5, 9, nil, nil], every: 60), in: window))
    #expect(replies.last == Sample(at: now - 120, value: 9))
    #expect(replies.chart.line.runs.map(\.places.count) == [3])
    #expect(LastReplies(samples([nil, nil], every: 60), in: window) == nil)
}

@Test func theLongestOutagesAreNamedFirst() {
    func span(_ state: UptimeStrip.State, _ from: Double, _ to: Double) -> UptimeStrip.Span {
        .init(state: state, from: now - from * 60, to: now - to * 60)
    }
    let strip = UptimeStrip([
        span(.unknown, 600, 500), span(.offline, 500, 480), span(.online, 480, 90), span(.offline, 90, 0),
    ])
    #expect(strip.named.map { $0.length / 60 } == [90, 20])
    #expect(
        strip.sentence { "\(Int(now.timeIntervalSince($0) / 60))" }
            == "Unknown for 1 h 40 min from 600. Offline for 20 min from 500. Offline for 1 h 30 min from 90.")
    #expect(UptimeStrip([span(.online, 600, 0)]).sentence { _ in "" } == "Online all the time.")
}

@Test func aSiteWithManyDevicesIsOneBar() {
    #expect(SiteBar(offline: 12, unknown: 0, online: 28) == .ticks(offline: 12, unknown: 0, online: 28))
    #expect(SiteBar(offline: 312, unknown: 0, online: 936) == .shares(offline: 0.25, unknown: 0))
}

@Suite struct PortFaceTests {
    private func face(_ count: Int, columns: Int = 12) -> PortFace {
        PortFace((1...count).map { ("\($0)", .free) }, columns: columns)
    }

    @Test func oddPortsStandAboveEvenOnes() {
        let tiles = face(48).tiles
        #expect(face(48).banks == 2 && face(48, columns: 24).banks == 1 && face(25).banks == 2)
        #expect(tiles[2].column == 1 && tiles[2].row == 0 && tiles[3].column == 1 && tiles[3].row == 1)
        #expect(tiles[24].bank == 1 && tiles[24].column == 0)
    }

    @Test func onlyTheEndsHaveNumbers() {
        #expect(face(48).tiles.compactMap(\.number) == ["1", "2", "23", "24", "25", "26", "47", "48"])
        #expect(face(5).tiles.compactMap(\.number) == ["1", "2", "4", "5"])
    }
}

import Foundation
import ServiceRadarDrawing
import Testing

private func whole(_ value: Double) -> String { String(format: "%.0f", value) }

@Test(arguments: Case.all["limits"].list)
func aMeasurementWithItsLimit(expected: Case) throws {
    let limit = expected["limit"].optionalNumber.map { Limit($0, expected["side"].text == "above" ? .above : .below) }
    let drawing = try #require(LimitDrawing(expected["samples"].samples, limit: limit, now: expected["now"].time))
    #expect(isClose(drawing.grid.map(\.value), expected["grid"].numbers))
    #expect(drawing.limitPlace == expected["limit_place"].optionalNumber)
    let runs = expected["runs"].list
    #expect(drawing.line.runs.map(\.isBeyond) == runs.map { $0["is_beyond"].flag })
    for (run, wanted) in zip(drawing.line.runs, runs) {
        #expect(isClose(numbers(run.places), wanted["places"].list.map(\.numbers)), "\(run)")
    }
    let last = if case .list = expected["last"] { [expected["last"].numbers] } else { [[Double]]() }
    #expect(numbers(drawing.line.last.map { [$0] } ?? []) == last)
    #expect(drawing.sentence(value: whole, time: clock) == expected["sentence"].text)
}

@Test func aMeasurementThatIsOverIsNotOfNow() throws {
    let start = Case.number(10).time
    let samples = [84.0, 88, 90].enumerated().map { Sample(at: start + Double($0) * 60, value: $1) }
    func sentence(limit: Double) throws -> String {
        let drawing = try #require(LimitDrawing(samples, limit: Limit(limit, .above), now: start + 3600))
        return drawing.sentence(isNow: false, value: whole, time: clock)
    }
    #expect(try sentence(limit: 85) == "At \(clock(start + 120)) 90, above the limit of 85 since \(clock(start + 60)).")
    #expect(
        try sentence(limit: 80) == "At \(clock(start + 120)) 90, above the limit of 80 since \(clock(start)) or longer."
    )
}

@Test func aSteadySmallLineIsInTheMiddle() {
    let now = Case.number(10).time
    let line = MeasuredLine(small: [Sample(at: now - 60, value: 5), Sample(at: now, value: 5)], limit: nil)
    #expect(numbers(line.runs[0].places) == [[0, 0.5], [1, 0.5]])
}

@Test func theMeasuresOfAnAlertOnOneAxis() throws {
    let expected = Case.all["score"]
    let (replies, failures, counts) = (expected["replies"], expected["failures"], expected["counts"])
    let lanes = [
        ScoreLane(
            name: "Reply time", value: "none", isFault: true, before: "2 ms",
            values: .replies(replies["samples"].samples, lastReply: replies["last_reply"].time)),
        ScoreLane(name: "Offline", value: "4 of 31", values: .failures(failures["steps"].steps)),
        ScoreLane(name: "Traffic", value: "none", values: .amounts([])),
        ScoreLane(
            name: "Drops", value: "15", values: .counts(counts["steps"].steps, every: counts["every"].number * 60)),
    ]
    let score = try #require(
        TimeScore(
            lanes, from: expected["start"].time, failedAt: expected["failed_at"].time,
            earlier: .init(at: expected["earlier"].time, what: "power lost"), now: expected["now"].time))
    try #require(score.lanes.map(\.lane.name) == ["Reply time", "Offline", "Drops"])
    if case .line(let runs, let end) = score.lanes[0].shape {
        #expect(isClose(runs.flatMap { numbers($0.places) }, replies["runs"].list.flatMap { $0.list.map(\.numbers) }))
        #expect(isClose(numbers(end.map { [$0] } ?? []), [replies["end"].numbers]))
    } else {
        Issue.record("the reply times are no line")
    }
    if case .steps(let places) = score.lanes[1].shape {
        #expect(isClose(numbers(places), failures["places"].list.map(\.numbers)))
    } else {
        Issue.record("the failures are no steps")
    }
    if case .bars(let bars) = score.lanes[2].shape {
        let wanted = counts["bars"].list
        #expect(isClose(bars.map { [$0.start, $0.end, $0.height] }, wanted.map { $0.list.prefix(3).map(\.number) }))
        #expect(bars.map(\.isAfterFailure) == wanted.map { $0[3].flag })
    } else {
        Issue.record("the counts are no bars")
    }
    #expect(score.sentence(time: clock) == expected["sentence"].text)
}

@Test(arguments: Case.all["ticks"].list)
func roundTimesOnAnAxis(expected: Case) throws {
    let zone = try #require(TimeZone(identifier: expected["zone"].text))
    let window = TimeWindow(start: expected["start"].time, now: expected["now"].time)
    #expect(window.ticks(atMost: expected["limit"].int, in: zone) == expected["ticks"].list.map(\.time))
}

@Test(arguments: Case.all["durations"].list)
func lengthsOfTimeInWords(expected: Case) { #expect(durationText(expected[0].number) == expected[1].text) }

@Test(arguments: Case.all["short_names"].list)
func aLongNameLosesItsMiddle(expected: Case) {
    #expect(shortened(expected[0].text, to: expected[1].int) == expected[2].text)
}

/// A bar of full height for one error would look like a storm of them.
@Test func aSingleErrorIsASmallBar() throws {
    let (start, end) = (Case.number(0).time, Case.number(60).time)
    let lane = ScoreLane(
        name: "Errors", value: "1", values: .counts([.init(at: Case.number(30).time, count: 1)], every: 300))
    let score = try #require(TimeScore([lane], from: start, failedAt: start, now: end))
    guard case .bars(let bars) = score.lanes[0].shape else {
        Issue.record("the counts are no bars")
        return
    }
    #expect(bars.map(\.height) == [0.2])
}

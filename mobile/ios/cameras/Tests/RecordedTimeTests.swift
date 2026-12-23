import Foundation
import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

@Suite struct RecordedTimeTests {
    private static let start = Date(serverText: "2026-06-12T10:00:00Z")!

    /// From and to in seconds after ten o'clock.
    private static func block(_ from: Double, _ to: Double, profile: String? = "main") -> RecordedTime.Block {
        RecordedTime.Block(id: "\(from)", time: start + from..<start + to, profile: profile)
    }

    private static func seconds(_ time: Range<Date>?) -> [Double]? {
        time.map { [$0.lowerBound.timeIntervalSince(start), $0.upperBound.timeIntervalSince(start)] }
    }

    @Test func readsTheServersTimeline() throws {
        let recorded = try RecordedTime(document: contract("camera_timeline"))
        #expect(recorded.parts.map { Self.seconds($0) } == [[0, 24], [40, 52]])
        let window = recorded.window(from: Self.start + 3)
        #expect(Self.seconds(window?.time) == [3, 24])
        #expect(window?.profile == "00000000-0000-4000-8000-0000000000c9")
        #expect(recorded.block(at: Self.start + 12) == "00000000-0000-4000-8000-000000000102")
        #expect(recorded.block(at: Self.start + 30) == nil)
    }

    /// The scenarios have a gap for each reason.
    @Test func aGapHasAReasonOnlyWhenTheServerHasOneForAllOfIt() {
        func reasons(_ found: (Double, Double?, String?)...) -> [String?] {
            let reasons = found.map { from, to, code in
                RecordedTime.Reason(start: Self.start + from, end: to.map { Self.start + $0 }, code: code)
            }
            return RecordedTime([Self.block(0, 10), Self.block(20, 30)], reasons: reasons)
                .gaps(of: Self.start..<Self.start + 100, now: Self.start + 100).map(\.reason)
        }
        #expect(reasons((10, 15, "run_stopped"), (15, 20, "run_stopped")) == ["The recording stopped"])
        #expect(reasons((10, 15, "run_stopped"), (15, 20, "nvr_refused")) == [nil])
        #expect(reasons((10, 15, "run_stopped"), (15, 20, nil)) == [nil])
        #expect(reasons((30, 40, "run_stopped")) == [nil, "The recording stopped"])
        #expect(reasons((10, 20, nil), (30, nil, "nvr_refused")) == [nil, "The recorder gave no video"])
        // Of a part of the time nothing is known.
        #expect(reasons((12, 20, "run_stopped")) == [nil] && reasons((10, 14, "run_stopped")) == [nil])
        #expect(reasons((10, 13, "run_stopped"), (17, 20, "run_stopped")) == [nil])
        #expect(reasons((10.9, 19.1, "run_stopped")) == ["The recording stopped"])
    }

    /// What goes on now is no gap of an earlier day.
    @Test func aGapThatGoesOnBeginsWithItsReport() {
        let recorded = RecordedTime(
            [Self.block(0, 10)], reasons: [.init(start: Self.start + 50, end: nil, code: "run_stopped")])
        func gaps(_ now: Double) -> [[Double]] {
            recorded.gaps(of: Self.start..<Self.start + 100, now: Self.start + now).map {
                [$0.start.timeIntervalSince(Self.start), $0.end.timeIntervalSince(Self.start), $0.isOpen ? 1 : 0]
            }
        }
        #expect(gaps(70) == [[50, 70, 1]] && gaps(500) == [[50, 100, 0]] && gaps(40) == [])
    }

    @Test func leavesOutWhatCannotBePlayedOrRead() throws {
        let document = """
            {"data":{"blocks":[
              {"id":"a","timeline_start_us":0,"timeline_end_us":1000000,"playable?":false},
              {"id":"b","timeline_start_us":5000000,"timeline_end_us":5000000,"playable?":true},
              {"id":"c"},
              {"id":"d","timeline_start_us":9000000,"timeline_end_us":10000000,"playable?":true}]}}
            """
        let recorded = try RecordedTime(document: Data(document.utf8))
        #expect(recorded.parts == [Date(timeIntervalSince1970: 9)..<Date(timeIntervalSince1970: 10)])
    }

    @Test func aWindowEndsAfterTenMinutesOrWithItsProfile() {
        let recorded = RecordedTime([
            Self.block(700, 1300, profile: "small"), Self.block(0, 400), Self.block(400.5, 800),
        ])
        #expect(recorded.parts.map { Self.seconds($0) } == [[0, 1300]])
        #expect(Self.seconds(recorded.window(from: Self.start + 100)?.time) == [100, 700])
        #expect(Self.seconds(recorded.window(from: Self.start + 750, profile: "main")?.time) == [750, 800])
        // Without one from before, the profile that goes on longer.
        #expect(Self.seconds(recorded.window(from: Self.start + 750)?.time) == [750, 1300])
        #expect(recorded.window(from: Self.start + 1300) == nil)
    }

    @Test func stepsOverTheStartsOfTheParts() {
        let recorded = RecordedTime([Self.block(0, 10), Self.block(20, 30), Self.block(40, 50)])
        func step(_ step: (Date) -> Date?, _ from: Double) -> Double? {
            step(Self.start + from)?.timeIntervalSince(Self.start)
        }
        #expect(step(recorded.start(after:), 5) == 20)
        #expect(step(recorded.start(after:), 20) == 40)
        #expect(step(recorded.start(after:), 45) == nil)
        #expect(step(recorded.start(before:), 25) == 0)
        #expect(step(recorded.start(before:), 35) == 20)
        #expect(step(recorded.start(before:), 5) == nil)
    }

    @Test(arguments: [
        ("2026-06-12T16:00:00Z", "2026-06-12T05:00:00Z", 24.0),
        // The clocks go forward and back in the night.
        ("2026-03-08T18:00:00Z", "2026-03-08T06:00:00Z", 23),
        ("2026-11-01T18:00:00Z", "2026-11-01T05:00:00Z", 25),
    ])
    func aDayGoesFromMidnightToMidnight(within: String, start: String, hours: Double) throws {
        let zone = try #require(TimeZone(identifier: "America/Chicago"))
        let day = RecordingDay(containing: try #require(Date(serverText: within)), zone: zone)
        #expect(day.time.lowerBound == Date(serverText: start))
        #expect(day.time.upperBound.timeIntervalSince(day.time.lowerBound) == hours * 3600)
        #expect(day.next.previous == day && day.previous.next == day)
        #expect(day.next.time.lowerBound == day.time.upperBound)
    }

    /// The clocks go back at 2 o'clock on the first of these days, and forward on the second.
    @Test(arguments: [
        ("2026-06-11T18:00:00Z", 14, 30, "2026-06-11T19:30:00Z"),
        ("2026-06-11T18:00:00Z", 0, 0, "2026-06-11T05:00:00Z"),
        ("2026-11-01T06:10:00Z", 1, 30, "2026-11-01T06:30:00Z"),
        ("2026-11-01T07:20:00Z", 1, 30, "2026-11-01T07:30:00Z"),
        ("2026-11-01T18:00:00Z", 23, 59, "2026-11-02T05:59:00Z"),
        ("2026-03-08T18:00:00Z", 2, 30, "2026-03-08T08:00:00Z"),
    ])
    func aChosenTimeIsOnTheOpenDay(position: String, hour: Int, minute: Int, wanted: String) throws {
        let position = try #require(Date(serverText: position))
        let day = RecordingDay(containing: position, zone: try #require(TimeZone(identifier: "America/Chicago")))
        #expect(day.time(hour: hour, minute: minute, near: position) == Date(serverText: wanted))
    }
}

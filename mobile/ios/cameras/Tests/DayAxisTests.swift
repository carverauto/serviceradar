import Foundation
import Testing

@testable import ServiceRadarCameras

@Suite struct DayAxisTests {
    private static let day = RecordingDay(
        containing: Date(serverText: "2026-06-12T10:00:00Z")!, zone: TimeZone(identifier: "UTC")!)

    /// In hours of the day.
    private static func axis(_ parts: [(Double, Double)], now: Double = 48) -> DayAxis {
        let start = day.time.lowerBound
        let blocks = parts.map { from, to in
            RecordedTime.Block(id: "\(from)", time: start + from * 3600..<start + to * 3600, profile: nil)
        }
        let recorded = RecordedTime(blocks)
        return DayAxis(day, recorded, gaps: recorded.gaps(of: day.time, now: start + 86_400), now: start + now * 3600)
    }

    private static func hour(_ time: Date) -> Double { time.timeIntervalSince(day.time.lowerBound) / 3600 }

    @Test func todayEndsNowAndRunsDownToMidnight() {
        let axis = Self.axis([(0, 9.5)], now: 9.5)
        #expect(axis.rows.map { Self.hour($0.time.lowerBound) } == (0...9).reversed().map(Double.init))
        #expect(axis.rows.first?.length == 0.5)
        #expect(Self.hour(axis.time(at: 1.5)) == 8)
        #expect(Self.hour(axis.time(at: 99)) == 0)
        #expect(axis.row(at: Self.day.time.lowerBound + 9 * 3600)?.id == axis.rows.first?.id)
    }

    @Test func theWordsOfAGapStandInTheHourOfItsMiddle() throws {
        let axis = Self.axis([(0, 5.5), (8, 24)])
        let noted = axis.rows.filter { !$0.notes.isEmpty }
        #expect(noted.map { Self.hour($0.time.lowerBound) } == [6])
        #expect(noted.first?.notes.first?.gap.length == "2 h 30 min")
        // The line of the gap goes through all of its hours.
        #expect(axis.rows.filter { !$0.gaps.isEmpty }.count == 3)
    }

    /// As with a recorder that starts again every few minutes.
    @Test func gapsCloseToEachOtherShareTheRoomOfOne() {
        let axis = Self.axis([(0, 10.1), (10.15, 10.2), (10.25, 10.3), (10.9, 24)])
        let row = axis.rows.first { Self.hour($0.time.lowerBound) == 10 }
        #expect(row?.gaps.count == 3)
        #expect(row?.notes.count == 2)
    }

    @Test func aPictureStandsWhereSomethingWasRecordedAndNoWordsAre() throws {
        let axis = Self.axis([(0, 9.25), (9.4, 10), (10.2, 12)])
        func picture(_ hour: Double) -> DayAxis.Picture? {
            axis.rows.first { Self.hour($0.time.lowerBound) == hour }?.picture
        }
        #expect(picture(11).map { Self.hour($0.time) } == 11.5)
        // The gap has the lower end of this hour.
        #expect(try #require(picture(10)).place + DayAxis.pictureLength <= 1 - DayAxis.noteLength + 0.001)
        // Here the words move down, so that the picture has room.
        #expect(picture(9).map { Self.hour($0.time) > 9.5 } == true)
        #expect(picture(13) == nil)
    }

    /// The words about a gap from 9:24 to 10:42 stand in the hour of its middle. The hour before has only its end.
    @Test func aPictureIsOfTheMiddleOfWhatWasRecorded() throws {
        let axis = Self.axis([(0, 9.4), (10.7, 12)])
        let picture = try #require(axis.rows.first { Self.hour($0.time.lowerBound) == 9 }?.picture)
        #expect(abs(Self.hour(picture.time) - 9.2) < 0.001)
        // As far down as there is room.
        #expect(abs(picture.place - (1 - DayAxis.pictureLength)) < 0.001)
    }

    @Test func aReasonStandsOnceAsLongAsItIsTheSame() {
        let start = Self.day.time.lowerBound
        var blocks: [RecordedTime.Block] = []
        var reasons: [RecordedTime.Reason] = []
        for (index, code) in ["run_stopped", "run_stopped", "nvr_refused", "nvr_refused"].enumerated() {
            let hour = start + Double(index) * 3600
            blocks.append(RecordedTime.Block(id: code, time: hour + 600..<hour + 3600, profile: nil))
            reasons.append(RecordedTime.Reason(start: hour, end: hour + 600, code: code))
        }
        let recorded = RecordedTime(blocks, reasons: reasons)
        let now = start + 4 * 3600
        let axis = DayAxis(Self.day, recorded, gaps: recorded.gaps(of: Self.day.time, now: now), now: now)
        #expect(axis.rows.flatMap(\.notes).map { $0.isRepeated } == [false, true, false, true])
    }
}

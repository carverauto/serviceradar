import Foundation
import ServiceRadarDrawing

/// Invented data: one night at an installation that does not exist.
enum Samples {
    static let zone = TimeZone(secondsFromGMT: 0) ?? .current
    static let now = at(26, 31)

    /// An hour over 23 is on the second day.
    static func at(_ hour: Int, _ minute: Int) -> Date {
        Date(timeIntervalSince1970: 1_768_435_200 + Double(hour * 60 + minute) * 60)
    }

    static func time(_ at: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: at)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static let failure = [
        FailedGroup(name: "core-sw-01", steps: [FailureStep(at: at(26, 14), count: 1)]),
        FailedGroup(name: "ups-02", steps: [FailureStep(at: at(26, 14), count: 1)]),
        FailedGroup(name: "3 switches", steps: [FailureStep(at: at(26, 15), count: 3)]),
        FailedGroup(
            name: "5 access points",
            steps: [FailureStep(at: at(26, 15), count: 2), FailureStep(at: at(26, 16), count: 3)]),
        FailedGroup(name: "2 cameras", steps: [FailureStep(at: at(26, 16), count: 2)]),
    ]

    static let largeFailure = [
        FailedGroup(name: "Core switches", steps: [FailureStep(at: at(26, 10), count: 2)]),
        FailedGroup(
            name: "Access switches",
            steps: [FailureStep(at: at(26, 11), count: 14), FailureStep(at: at(26, 13), count: 10)]),
        FailedGroup(
            name: "Access points",
            steps: [
                FailureStep(at: at(26, 11), count: 60), FailureStep(at: at(26, 12), count: 90),
                FailureStep(at: at(26, 16), count: 34),
            ]),
        FailedGroup(name: "Cameras", steps: [FailureStep(at: at(26, 12), count: 41)]),
    ]

    static let sites = [
        FailedSite(name: "Harbor West", devices: 62, offline: 41, at: at(26, 9)),
        FailedSite(name: "Mill Street", devices: 88, offline: 18, at: at(26, 17)),
        FailedSite(name: "Old Town", devices: 44, offline: 12, at: at(26, 28)),
    ]

    static let day = DayLanes(
        [
            SiteOutages(name: "Harbor West", outages: [Outage(from: at(15, 40), to: at(16, 46), devices: 12)]),
            SiteOutages(
                name: "Mill Street",
                outages: [
                    Outage(from: at(12, 5), to: at(12, 7), devices: 1),
                    Outage(from: at(24, 52), to: at(25, 10), devices: 4),
                ]),
            SiteOutages(name: "Old Town", outages: [Outage(from: at(5, 0), to: at(6, 30), devices: 2)]),
        ], otherSites: 4, now: now)

    static let oneDay = DayLanes(
        [SiteOutages(name: "", outages: [Outage(from: at(20, 10), to: at(21, 0), devices: 3)])], otherSites: 0,
        now: now)

    /// A line without chance, so that each picture is the same.
    static func wave(_ count: Int, from: Date, every: Double, _ value: (Double) -> Double) -> [Sample] {
        (0..<count).map { Sample(at: from + Double($0) * every * 60, value: value(Double($0))) }
    }

    static let disk = wave(97, from: at(20, 31), every: 3.75) { 71 + $0 * 0.177 + 0.3 * sin($0 * 1.7) }
    static let battery = wave(40, from: at(25, 52), every: 1) { $0 == 20 ? .nan : max(4, 60 - $0 * 1.5) }
    static let charge = ValueChart(battery, in: TimeWindow(start: at(25, 52), now: now), bucket: 60, whole: 100)
    static let replies = LastReplies(
        wave(23, from: at(25, 52), every: 1) { 3 + sin($0 * 0.8) },
        in: TimeWindow(start: at(25, 52), now: now))
    static let uptime = UptimeStrip([
        .init(state: .unknown, from: at(2, 31), to: at(6, 0)), .init(state: .online, from: at(6, 0), to: at(15, 40)),
        .init(state: .offline, from: at(15, 40), to: at(16, 46)), .init(state: .online, from: at(16, 46), to: now),
    ])
    static let ports: [(number: String, mark: PortFace.Mark)] = (1...26).map { number in
        let mark: PortFace.Mark =
            switch number {
            case 4: .down
            case 9: .errors(0.3)
            case 12: .unknown
            case 14...18: .free
            case 25: .used(0.95)
            default: .used(Double(number) / 40)
            }
        return (String(number), mark)
    }
    static let link = wave(40, from: at(25, 52), every: 1) { 70 + 6 * sin($0 * 0.9) + ($0 > 33 ? 16 : 0) }

    static let score = TimeScore(
        [
            ScoreLane(
                name: "Reply time", value: "none for 17 min", isFault: true, before: "2 ms",
                values: .replies(
                    wave(30, from: at(25, 45), every: 1) { 2 + 0.2 * sin($0 * 2) + max(0, $0 - 26) * 2.4 },
                    lastReply: at(26, 14))),
            ScoreLane(name: "Offline at Harbor West", value: "12 of 31", values: .failures(failure.flatMap(\.steps))),
            ScoreLane(
                name: "Uplink traffic", value: "96 Mbit/s", before: "410",
                values: .amounts(wave(47, from: at(25, 45), every: 1) { $0 < 29 ? 400 + 25 * sin($0 / 3) : 96 })),
            ScoreLane(
                name: "Errors in the logs", value: "57 since 02:14",
                values: .counts(
                    (0..<46).map { minute in
                        FailureStep(
                            at: at(25, 45 + minute),
                            count: minute < 29 ? (minute % 7 == 2 ? 1 : 0) : max(1, 41 - minute))
                    }, every: 60)),
        ], from: at(25, 45), failedAt: at(26, 14), earlier: .init(at: at(25, 52), what: "power lost"), now: now)
}

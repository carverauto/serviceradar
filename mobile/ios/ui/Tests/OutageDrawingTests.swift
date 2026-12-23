import Foundation
import ServiceRadarDrawing
import Testing

@Test(arguments: Case.all["failures"].list)
func theOrderOfFailure(expected: Case) throws {
    let groups = expected["groups"].list.map { FailedGroup(name: $0["name"].text, steps: $0["steps"].steps) }
    let order = try #require(FailureOrder(groups, now: expected["now"].time))
    #expect(isClose([order.firstPlace, order.height], [expected["first"].number, expected["height"].number]))
    for (row, wanted) in zip(order.rows, expected["rows"].list) {
        #expect(row.count == wanted["count"].optionalNumber.map(Int.init), "\(row.name)")
        #expect(row.isFirst == wanted["is_first"].flag, "\(row.name)")
        #expect(abs(row.top - wanted["top"].number) < 0.001, "\(row.name)")
        #expect(isClose(row.bars.map { [$0.start, $0.top, $0.height] }, wanted["bars"].list.map(\.numbers)), "\(row)")
    }
    #expect(order.sentence(time: clock) == expected["sentence"].text)
}

@Test func theOrderOfSites() throws {
    let expected = Case.all["sites"]
    let sites = expected["sites"].list.map {
        FailedSite(name: $0["name"].text, devices: $0["devices"].int, offline: $0["offline"].int, at: $0["at"].time)
    }
    let order = try #require(SiteOrder(sites, now: expected["now"].time))
    #expect(abs(order.height - expected["height"].number) < 0.001)
    #expect(order.rows.count == expected["rows"].list.count)
    for (row, wanted) in zip(order.rows, expected["rows"].list) {
        let found = [row.start, row.top, row.blockTop, row.blockHeight, row.offlineHeight]
        let numbers =
            [wanted["start"].number, wanted["top"].number] + wanted["block"].numbers + [wanted["offline"].number]
        #expect(isClose(found, numbers), "\(row)")
    }
    #expect(order.sentence(time: clock) == expected["sentence"].text)
}

@Test func nothingIsDrawnWithoutAFailure() {
    let now = Case.all["sites"]["now"].time
    #expect(FailureOrder([FailedGroup(name: "2 cameras", steps: [FailureStep(at: now, count: 0)])], now: now) == nil)
    #expect(SiteOrder([FailedSite(name: "Mill Street", devices: 4, offline: 0, at: now)], now: now) == nil)
}

@Test(arguments: Case.all["days"].list)
func theOutagesOfADay(expected: Case) {
    let sites = expected["sites"].list.map { site in
        SiteOutages(
            name: site["name"].text,
            outages: site["outages"].list.map { Outage(from: $0[0].time, to: $0[1].optionalTime, devices: $0[2].int) })
    }
    let lanes = DayLanes(sites, otherSites: expected["other_sites"].int, now: Case.number(1440).time)
    for (row, wanted) in zip(lanes.rows, expected["rows"].list) {
        #expect(isClose(row.blocks.map { [$0.start, $0.end, $0.depth] }, wanted["blocks"].list.map(\.numbers)))
        #expect(row.named == wanted["named"].optionalNumber.map { row.blocks[Int($0)] })
        #expect(row.label == wanted["label"].text)
    }
    #expect(lanes.sentence == expected["sentence"].text)
}

@Test(arguments: Case.all["events"].list)
func theBarsBesideTheEvents(expected: Case) {
    let marks: [EventMark] = expected["marks"].list.map {
        switch $0.text {
        case "critical": .open(.critical)
        case "warning": .open(.warning)
        case "over": .over(600)
        default: .action
        }
    }
    let lanes = EventLanes(marks)
    #expect(lanes.lanes == expected["lanes"].list.map { $0.optionalNumber.map(Int.init) })
    #expect(marks.indices.map(lanes.passing) == expected["passing"].list.map { $0.list.map(\.int) })
}

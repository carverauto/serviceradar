import XCTest

final class AlertTests: XCTestCase {
    @MainActor func testSnoozesAcknowledgesAndResolvesAnAlert() throws {
        let phone = try Phone(self)
        let first = "CPU usage is high on host01.example.com"
        phone.signInFromStart()
        phone.openTab("Alerts")
        phone.tap("Search")
        phone.see(phone.app.buttons["Status: Open"])
        phone.see(phone.saying(first)).tap()
        phone.tap("Acknowledge")
        phone.see(phone.saying("You acknowledged it at "))
        phone.seeNoLonger(phone.app.buttons["Snooze"])

        // The server gets it only when the user says so again.
        try StubServer.add(.init(path: StubServer.action("resolve", onAlert: 1), status: 503, times: 1))
        phone.tap("Resolve")
        phone.see(textWith: "Not resolved. localhost:8443 cannot answer right now. Try again in a moment.")
        phone.tap("Resolve")
        phone.see(phone.saying("You resolved it at "))
        phone.seeNoLonger(phone.app.buttons["Resolve"])
        phone.scroll(to: phone.element("All details")).tap()
        phone.scroll(to: phone.labelled("Acknowledged, by operator@example.com"))
        phone.goBack()

        // It leaves the list with the next refresh, which can also come by itself.
        phone.see(phone.app.buttons["Status: Open"])
        phone.swipe(from: 0.45, to: 0.85)
        phone.seeNoLonger(phone.saying(first))
        phone.see(phone.saying("Disk is almost full on host02.example.com")).tap()
        phone.tap("End snooze")
        phone.tap("Snooze")
        phone.see(phone.labelled("1 hour, until ")).tap()
        phone.see(phone.saying("Snoozed until "))
        phone.see(phone.app.buttons["End snooze"])
        let snooze = StubServer.action("snooze", onAlert: 2)
        XCTAssertEqual(["1h"], try StubServer.requests().filter { $0.path == snooze }.map(\.body?.duration))
        phone.goBack()
        phone.goBack()

        phone.see(phone.app.segmentedControls.buttons["Resolved 4"]).tap()
        phone.see(phone.labelled("Resolved, \(first)"))
    }

    @MainActor func testAcknowledgesFromTheRedBarAndTheList() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.tap("Acknowledge")
        // The oldest critical alert is the first one in both.
        phone.waitForRequest("the first one") { $0.path == StubServer.action("acknowledge", onAlert: 25) }

        phone.openTab("Alerts")
        phone.see(phone.saying("12 critical alerts"))
        phone.see(text: "No answer to ping on host23.example.com").tap()
        phone.see(text: "History of this alert")
        phone.seeNoLonger(phone.app.tabBars.firstMatch)
        phone.goBack()
        phone.see(phone.app.tabBars.firstMatch)
        phone.tap("Acknowledge all 12")
        phone.waitForRequest("the second one") { $0.path == StubServer.action("acknowledge", onAlert: 23) }
        phone.waitUntil("all are acknowledged") { (try? StubServer.count(of: "acknowledge")) == 13 }
        phone.see(text: "Acknowledged by you")
    }

    @MainActor func testAsksBeforeItResolvesWhileTheDeviceIsOffline() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Alerts")
        phone.tap("Search")
        phone.askToResolveWhileOffline()
        phone.tap("Keep it open")
        phone.tap("More")
        phone.tap("Resolve")
        phone.tap("Resolve anyway")
        phone.see(phone.saying("You resolved it at "))
        XCTAssertEqual(1, try StubServer.count(of: "resolve"))
    }

    @MainActor func testShowsWhatHappenedAroundAnAlert() throws {
        let phone = try Phone(self)
        try StubServer.tell("outage")
        phone.signInFromStart()
        phone.openTab("Alerts")
        // The red band has the only button with this name.
        phone.tap("Open")
        phone.scroll(to: phone.element("12 of 31 devices are offline at Porto"))
        phone.scroll(to: phone.element("Logs at that time"))
        phone.scroll(to: phone.element("History of this alert"))
        phone.scroll(to: phone.element("All details")).tap()
        phone.scroll(to: phone.labelled("Alert ID, "))
    }
}

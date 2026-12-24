import XCTest

final class DeviceTests: XCTestCase {
    @MainActor func testPagesFiltersAndSearchesTheDevices() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Devices")
        // The tab begins with the devices that are online.
        phone.see(text: "host01.example.com")
        XCTAssertFalse(phone.element("host02.example.com").exists)
        phone.tap("All 45")
        // One list by name, whatever their state is.
        phone.scroll(to: phone.element("host02.example.com"))
        phone.scroll(to: phone.element("host03.example.com"))

        phone.tap("Search")
        try StubServer.add(.init(path: StubServer.queries(of: "devices"), status: 503, times: 1))
        phone.tap("Availability")
        phone.tap("Offline")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("devices-failed")
        phone.tap("Try again")
        phone.see(text: "host42.example.com")
        XCTAssertFalse(phone.element("host01.example.com").exists)
        phone.tap("Availability: Offline")
        phone.tap("Any")

        let field = phone.scrollToSearchField()
        phone.write("host21", in: field)
        phone.see(text: "host21.example.com")
        phone.seeNoLonger(phone.element("host02.example.com"))
        phone.write("192.0.2.10", in: field)
        phone.see(text: "host10.example.com")
        phone.write("nothing like this", in: field)
        phone.see(text: "No devices match.")

        phone.tap("Close search")
        phone.see(text: "host02.example.com")
        phone.scroll(to: phone.element("host21.example.com"))
        phone.waitForRequest("the second page") { $0.body?.cursor == "20" }
        phone.scroll(to: phone.element("host45.example.com"))
        phone.waitForRequest("the third page") { $0.body?.cursor == "40" }
    }

    @MainActor func testKeepsTheChosenDevicesAfterOneWasOpen() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.see(phone.app.buttons["Online 35"])
        phone.tap("Offline 5")
        phone.scroll(to: phone.element("host02.example.com")).tap()
        phone.see(phone.labelled("Offline for "))
        phone.goBack()
        phone.see(text: "host42.example.com")
        XCTAssertFalse(phone.element("host01.example.com").exists)

        try StubServer.tell("calm")
        phone.pull(until: phone.app.buttons["Offline 0"])
        phone.see(phone.app.buttons["Online 214"])
        phone.tap("Offline 0")
        phone.see(text: "No device is offline.")
    }

    @MainActor func testShowsWhenADeviceDidNotAnswer() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.tap("All 45")
        phone.scroll(to: phone.element("host01.example.com")).tap()
        phone.seeWholeDevice()
        phone.scroll(to: phone.app.buttons["All times"]).tap()
        phone.see(phone.labelled("Offline for 10 min"))
    }

    @MainActor func testShowsADeviceAndTriesAFailedSectionAgain() throws {
        let phone = try Phone(self)
        // The other sections of the page must show nevertheless.
        try StubServer.add(.init(path: StubServer.queries(of: "interfaces"), status: 503, times: 1))
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.tap("All 45")
        phone.scroll(to: phone.element("host01.example.com")).tap()
        phone.seeWholeDevice()
        phone.see(phone.saying("CPU usage is high on host01.example.com"))
        phone.scroll(to: phone.app.buttons["Try again"])
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("device-section-failed")
        phone.tap("Try again")
        phone.see(phone.app.buttons["All 12 ports"])
        phone.seeWholeDevice()
        phone.scroll(to: phone.app.buttons["All 12 ports"]).tap()
        phone.see(text: "eth01").tap()
        phone.see(phone.labelled("Up, "))
        phone.scroll(to: phone.app.buttons["Time: 24 hours"]).tap()
        phone.tap("1 hour")
        phone.see(phone.labelled("In, last 1 hour"))
        phone.tap("Out")
        phone.see(phone.labelled("Out, last 1 hour"))
        phone.goBack()
        phone.scroll(to: phone.element("eth12"))
        phone.goBack()

        phone.scroll(to: phone.app.buttons["Memory"]).tap()
        phone.scroll(to: phone.app.buttons["Time: 24 hours"]).tap()
        phone.tap("1 hour")
        phone.scroll(to: phone.labelled("Memory, last 1 hour"))
        phone.scroll(to: phone.element("SITE01 entrance")).tap()
        phone.see(text: "Connecting")
        phone.goBack()
        phone.scroll(to: phone.app.buttons["Logs"]).tap()
        phone.see(text: "Request 41 failed: connection refused")
        phone.see(phone.app.buttons["Remove Device: sr:00000000-0000-4000-8000-000000000101"])
        phone.goBack()
        phone.scroll(to: phone.element("Name, Switch 1"))
        phone.scroll(to: phone.element("MAC address, 00:00:5E:00:53:01"))
        // The answers to the alert have a button with the same name.
        phone.see(phone.app.navigationBars.buttons["More"]).tap()
        phone.tap("Open in browser")
        phone.seeInBrowser("/devices/sr:00000000-0000-4000-8000-000000000101")
    }

    @MainActor func testGoesFromADeviceToTheChartOfAPort() throws {
        let phone = try Phone(self)
        try StubServer.tell("outage")
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.tap("Search")
        phone.write("sw-02", in: phone.scrollToSearchField())
        phone.see(text: "core-sw-02").tap()
        phone.seeWholeDevice()
        phone.scroll(to: phone.element("34 of 48 ports are up"))
        // The ports that work stand before the line about the faults.
        let faults = phone.scroll(to: phone.element("2 ports are down, 2 have errors"))
        let busiest = phone.see(text: "ge-0/0/1")
        XCTAssertLessThanOrEqual(busiest.frame.maxY, faults.frame.minY, "the faults stand before the ports that work")
        phone.scroll(to: busiest).tap()
        // All of its chart, without scrolling.
        let chart = phone.see(phone.labelled("In, last 24 hours"))
        let tabs = phone.app.tabBars.firstMatch
        let bottom = tabs.exists ? tabs.frame.minY : phone.app.frame.maxY
        phone.waitUntil("the whole chart") { chart.frame.maxY <= bottom && chart.frame.minY > 0 }
        phone.goBack()

        phone.scroll(to: phone.element("2 ports are down, 2 have errors")).tap()
        phone.see(text: "ge-0/0/12")
        phone.goBack()
        phone.scroll(to: phone.app.buttons["All 50 ports"]).tap()
        phone.see(phone.app.buttons["Down 14"])
        phone.see(text: "ge-0/0/2")
        XCTAssertFalse(phone.element("ge-0/0/7").exists)
        phone.screenshot("ports")
        phone.tap("Down 14")
        phone.screenshot("ports-down")
        phone.see(text: "ge-0/0/7").tap()
        phone.see(phone.app.buttons["Out"])
        phone.goBack()
        // The choice stays.
        phone.see(text: "ge-0/0/12")
        phone.tap("All 50")
        phone.see(phone.saying("Down, Link to wan-1"))
    }
}

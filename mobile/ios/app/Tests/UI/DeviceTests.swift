import XCTest

final class DeviceTests: XCTestCase {
    @MainActor func testPagesFiltersAndSearchesTheDevices() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Devices")
        // Those that are offline come first.
        phone.see(text: "host02.example.com")

        try StubServer.add(.init(path: StubServer.queries(of: "devices"), status: 503, times: 1))
        phone.tap("Availability")
        phone.tap("Offline")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("devices-failed")
        phone.tap("Try again")
        phone.see(text: "host42.example.com")
        XCTAssertFalse(phone.element("host03.example.com").exists)
        phone.tap("Availability: Offline")
        phone.tap("Any")
        phone.see(text: "host03.example.com")

        phone.scroll(to: phone.element("host21.example.com"))
        phone.waitForRequest("the second page") { $0.body?.cursor == "20" }
        phone.scroll(to: phone.element("host45.example.com"))
        phone.waitForRequest("the third page") { $0.body?.cursor == "40" }

        let field = phone.scrollToSearchField()
        phone.write("host21", in: field)
        phone.seeNoLonger(phone.element("host45.example.com"))
        phone.see(text: "host21.example.com")
        phone.write("192.0.2.10", in: field)
        phone.see(text: "host10.example.com")
        phone.write("nothing like this", in: field)
        phone.see(text: "No devices match.")
    }

    @MainActor func testShowsADeviceAndTriesAFailedSectionAgain() throws {
        let phone = try Phone(self)
        // The other sections of the page must show nevertheless.
        try StubServer.add(.init(path: StubServer.queries(of: "interfaces"), status: 503, times: 1))
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.scroll(to: phone.element("host01.example.com")).tap()
        phone.see(phone.labelled("Online for "))
        phone.scroll(to: phone.element("Offline to Online"))
        phone.scroll(to: phone.saying("CPU usage is high on host01.example.com"))
        phone.scroll(to: phone.labelled("Line chart from "))
        phone.scroll(to: phone.element("Disk (average)"))

        phone.scroll(to: phone.app.buttons["Try again"])
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("device-section-failed")
        phone.tap("Try again")
        phone.scroll(to: phone.element("eth01")).tap()
        phone.see(text: "Alias, Uplink to SITE02")
        phone.scroll(to: phone.app.buttons["Time: Last 24 hours"]).tap()
        phone.tap("Last hour")
        phone.see(phone.app.buttons["Time: Last hour"])
        phone.scroll(to: phone.labelled("Line chart from "))
        phone.goBack()
        phone.scroll(to: phone.app.buttons["All interfaces"]).tap()
        phone.scroll(to: phone.element("eth12"))
        phone.goBack()

        phone.scroll(to: phone.element("SITE01 entrance")).tap()
        phone.see(text: "Connecting")
        phone.goBack()
        phone.scroll(to: phone.app.buttons["Logs"]).tap()
        phone.see(text: "Request 41 failed: connection refused")
        phone.see(phone.app.buttons["Remove Device: sr:00000000-0000-4000-8000-000000000101"])
        phone.goBack()
        phone.scroll(to: phone.element("Name, Switch 1"))
        phone.scroll(to: phone.element("MAC address, 00:00:5E:00:53:01"))
        phone.scroll(to: phone.app.buttons["Open in browser"]).tap()
        phone.seeInBrowser("/devices/sr:00000000-0000-4000-8000-000000000101")
    }
}

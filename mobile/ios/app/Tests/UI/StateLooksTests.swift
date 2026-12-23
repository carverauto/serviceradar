import XCTest

/// Pictures of Home, Alerts and an alert in every state of an installation, for people to look at.
final class StateLooksTests: XCTestCase {
    @MainActor func testLight() throws { try tour(.light) }

    /// Runs where the simulator is dark.
    @MainActor func testDark() throws { try tour(.dark) }

    @MainActor func testLargestText() throws { try tour(.largestText) }

    @MainActor private func tour(_ look: Phone.Look) throws {
        let phone = try Phone(self, look)
        try StubServer.tell("outage")
        phone.signInFromStart()
        phone.see(text: "12 devices are offline at Porto")
        phone.screenshot("home-critical")
        phone.scroll(to: phone.app.buttons["All alerts"])
        phone.screenshot("home-critical-hours")
        phone.openTab("Explore")
        phone.see(phone.labelled("Critical, core-sw-01 is offline"))
        phone.screenshot("explore-red-bar")
        try alerts(phone)

        // The outage begins anew, and its alert is acknowledged.
        phone.app.terminate()
        try StubServer.tell("outage")
        phone.app.launch()
        phone.tap("Acknowledge")
        phone.see(phone.app.buttons["Resolve"])
        phone.screenshot("home-acknowledged")
        for (story, title) in [
            ("fault", "ap-12 is offline at Hamburg"),
            ("warnings", "No device is offline, 2 warnings are open"),
            ("three_sites", "71 devices are offline at 3 sites"),
            ("very_many", "312 devices are offline at Lisbon"),
            ("no_sites", "12 devices are offline"),
            ("empty", "No devices yet"),
            ("unknown", "2 devices are unknown"),
            ("one_site", "All 64 devices are online"),
            // The last one has no open alerts.
            ("calm", "All 214 devices are online"),
        ] {
            try StubServer.tell(story)
            phone.pull(until: phone.element(title))
            phone.screenshot("home-\(story.replacingOccurrences(of: "_", with: "-"))")
        }
        phone.openTab("Alerts")
        phone.pull(until: phone.element("No open alerts"))
        phone.screenshot("alerts-none")

        try StubServer.add(.init(path: StubServer.queries(of: "alerts"), status: 503))
        phone.openTab("Home")
        phone.pull(until: phone.labelled("No answer since "))
        phone.screenshot("home-old")
    }

    /// Starts at an outage with one alert that nobody has.
    @MainActor private func alerts(_ phone: Phone) throws {
        phone.openTab("Alerts")
        phone.see(phone.app.buttons["Open"])
        phone.screenshot("alerts")
        phone.scroll(to: phone.app.buttons["Open"], inList: true).tap()
        phone.see(text: "History of this alert")
        phone.seeNoLonger(phone.app.tabBars.firstMatch)
        phone.screenshot("alert")
        phone.scroll(to: phone.element("All details"))
        phone.screenshot("alert-below")
        phone.backToList()

        phone.scroll(to: phone.app.buttons["Open"], inList: true).tap()
        phone.scroll(to: phone.app.buttons["Snooze"]).tap()
        phone.see(phone.labelled("15 minutes, until "))
        phone.screenshot("alert-snooze")
        phone.scroll(to: phone.app.buttons["Cancel"]).tap()
        phone.seeNoLonger(phone.app.buttons["Cancel"])
        phone.scroll(to: phone.app.buttons["More"]).tap()
        phone.tap("Resolve")
        phone.see(text: "Resolve while core-sw-01 is offline?")
        phone.screenshot("alert-resolve")
        phone.scroll(to: phone.app.buttons["Keep it open"]).tap()
        phone.seeNoLonger(phone.app.buttons["Keep it open"])
        phone.backToList()

        phone.scroll(to: phone.element("Warning, db-02 disk is 88% full"), inList: true).tap()
        phone.see(text: "History of this alert")
        phone.screenshot("alert-limit")
        phone.backToList()

        try StubServer.tell("very_many")
        // Only then there are numbers of the server above the alerts.
        phone.pull(until: phone.element("All open alerts"))
        phone.screenshot("alerts-very-many")
    }
}

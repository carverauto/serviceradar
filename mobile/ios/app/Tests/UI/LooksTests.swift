import XCTest

/// Pictures of every screen for people to look at. That each screen works is up to the other tests.
final class LooksTests: XCTestCase {
    @MainActor func testLight() throws { try tour(.light) }

    /// Has a target of its own, which makes the simulator dark.
    @MainActor func testDark() throws { try tour(.dark) }

    @MainActor func testLargestText() throws { try tour(.largestText) }

    @MainActor private func tour(_ look: Phone.Look) throws {
        let phone = try Phone(self, look)
        phone.see(phone.app.buttons["Connect"])
        phone.screenshot("connect")
        phone.connect(to: StubServer.deadAddress)
        phone.see(textWith: "localhost:9 cannot be reached.")
        phone.screenshot("connect-refused")

        phone.connect(to: StubServer.address)
        phone.see(text: "Sign in to localhost:8443")
        XCTAssertEqual(look == .dark, phone.isDark)
        phone.screenshot("sign-in")
        phone.signIn { phone.screenshot("browser") }

        phone.seeHome()
        phone.openTab("Explore")
        phone.see(phone.app.navigationBars["Explore"])
        phone.screenshot("explore")

        phone.openHomeDashboard()
        phone.see(text: "42")
        phone.screenshot("dashboard-1")
        let last = phone.element("Flows need StarRocks on this installation")
        var page = 2
        while !(last.exists && last.isHittable), page < 30 {
            phone.swipe(from: 0.8, to: 0.3)
            phone.screenshot("dashboard-\(page)")
            page += 1
        }
        XCTAssertTrue(last.exists)
        phone.goBack()

        phone.openCatalog()
        phone.see(text: "Favorites")
        phone.screenshot("dashboards")
        phone.scroll(to: phone.element("SITE01")).tap()
        phone.see(text: "Closet A")
        phone.screenshot("folder")
        phone.goBack()
        maps(phone)

        phone.tap("Search")
        phone.write("site", in: phone.searchField)
        phone.see(text: "SITE01 overview")
        phone.screenshot("search")

        try StubServer.add(.init(path: StubServer.dashboards, status: 503, retryAfter: 120))
        phone.app.terminate()
        phone.app.launch()
        phone.seeHome()
        phone.openCatalog()
        phone.see(textWith: "localhost:8443 cannot answer right now.")
        phone.screenshot("dashboards-failed")
        phone.goBack()
        observability(phone)
        queries(phone)
        devices(phone)
        cameras(phone)
        phone.openAccountMenu("About ServiceRadar")
        phone.see(phone.labelled("Version "))
        phone.screenshot("about")
        phone.tap("Done")
        lock(phone)
    }

    /// Starts and ends in the catalog.
    @MainActor private func maps(_ phone: Phone) {
        let map = phone.openMap("Site map", withPoint: .critical)
        phone.screenshot("map")
        map.tap()
        phone.see(text: "Status, down")
        phone.screenshot("map-row")
        phone.tap("OK")
        phone.scroll(to: phone.app.buttons["Show as list"])
        phone.screenshot("map-below")
        phone.tap("Show as list")
        phone.see(text: "Sites (8)")
        phone.screenshot("map-list")
        phone.swipe(from: 0.8, to: 0.3)
        phone.screenshot("map-list-below")
        phone.tap("OK")
        map.pinch(withScale: 6, velocity: 3)
        phone.screenshot("map-closer")
        phone.goBack()

        _ = phone.openMap("Terminal map", withPoint: .ok)
        phone.screenshot("map-tiles")
        phone.goBack()
    }
}

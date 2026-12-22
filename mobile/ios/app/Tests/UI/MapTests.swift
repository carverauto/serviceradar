import XCTest

final class MapTests: XCTestCase {
    @MainActor func testShowsASiteAndAllRowsOfAMap() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        let map = phone.openMap("Site map", withPoint: .critical)
        XCTAssertEqual(
            "Map. Links: 6 rows. Backup links: 2 rows. Access points: 66 rows. Sites: 8 rows. Names: 8 rows.",
            map.label)

        map.tap()
        phone.see(phone.app.navigationBars.staticTexts["SITE01"])
        phone.see(text: "Status, down")
        phone.see(text: "Ap count, 120")
        phone.see(phone.app.buttons["Open device in browser"])
        phone.tap("OK")

        phone.scroll(to: phone.app.buttons["Show as list"]).tap()
        phone.scroll(to: phone.labelled("SITE07, ")).tap()
        phone.see(text: "Ap count, 360")
        phone.tap("Sites")
        phone.tap("OK")

        phone.scroll(to: phone.labelled("This app cannot show the map layer \"Coverage\""))
    }

    @MainActor func testAFingerScrollsPastTheMapAndBack() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        let map = phone.openMap("Site map", withPoint: .critical)
        phone.scroll(to: phone.element("host08.example.com"))
        phone.swipe(from: 0.7, to: 0.2)
        XCTAssertFalse(map.exists && map.isHittable)
        for _ in 0..<10 where !(map.exists && map.isHittable) { phone.swipe(from: 0.4, to: 0.8) }
        // The map was closed meanwhile, and starts again.
        phone.waitUntil("the map is drawn again") { phone.shows(.critical, inMiddleOf: map) }

        let page = phone.app.buttons["Open full dashboard"]
        // Under the title bar it counts as hittable, but the bar takes the tap.
        let bar = phone.app.navigationBars.firstMatch
        for _ in 0..<10 where page.frame.minY < bar.frame.maxY { phone.swipe(from: 0.4, to: 0.6) }
        phone.tap("Open full dashboard")
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(browser.wait(for: .runningForeground, timeout: 20))
        phone.see(browser.staticTexts["/dashboards/site-map"])
    }
}

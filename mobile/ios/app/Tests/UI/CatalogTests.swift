import XCTest

final class CatalogTests: XCTestCase {
    @MainActor func testBrowsesTheFoldersAndBack() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Dashboards")
        // From the second page.
        phone.scroll(to: phone.element("WAN links"))
        phone.swipe(from: 0.3, to: 0.9)

        phone.see(text: "SITE01").tap()
        phone.see(text: "Access switches")
        phone.see(text: "Closet A").tap()
        phone.see(text: "Closet template").tap()
        phone.see(text: "42")
        phone.goBack()

        // The names of the folders above lead back to them.
        phone.see(phone.app.collectionViews.buttons["SITE01"]).tap()
        phone.see(text: "Access switches")
        phone.goBack()
        phone.see(text: "Network map")
    }

    @MainActor func testFindsAndOpensADashboard() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Dashboards")
        phone.tap("Search")
        let field = phone.app.searchFields.firstMatch
        phone.write("nothing like this", in: field)
        phone.see(text: "Nothing was found for \"nothing like this\".")
        phone.write("closet", in: field)
        phone.see(text: "Closet A")
        phone.see(text: "Closet template").tap()
        phone.see(text: "42")
    }

    @MainActor func testKeepsAFavorite() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Dashboards")
        phone.tap("Favorite Network map")
        phone.see(phone.app.buttons["Remove favorite Network map"])

        // Signing in again asks the server.
        phone.openAccountMenu("Sign out")
        phone.signIn()
        phone.see(text: "SITE01 overview")
        phone.openTab("Dashboards")
        phone.see(phone.app.buttons["Remove favorite Network map"])
    }

    @MainActor func testOpensAPackageDashboardInTheBrowser() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Dashboards")
        phone.see(text: "Network map").tap()
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(browser.wait(for: .runningForeground, timeout: 20))
        phone.see(browser.staticTexts["/dashboard/network-map"])
    }
}

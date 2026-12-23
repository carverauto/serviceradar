import XCTest

final class HomeTests: XCTestCase {
    private static let outage = "12 devices are offline at Porto"
    private static let alert = "core-sw-01 is offline"

    @MainActor func testTheRedBarOpensAndAcknowledgesTheAlertOfHome() throws {
        let phone = try signIn(to: "outage")
        phone.see(text: Self.outage)
        phone.scroll(to: phone.element("Last 12 hours"))

        phone.openTab("Devices")
        phone.see(phone.labelled("Critical, \(Self.alert)")).tap()
        phone.see(phone.labelled("Critical, \(Self.alert), Critical, at Porto"))
        phone.goBack()
        phone.tap("Acknowledge")
        phone.seeNoLonger(phone.app.buttons["Acknowledge"])
        XCTAssertEqual(1, try StubServer.count(of: "acknowledge"))

        phone.openTab("Home")
        phone.see(phone.app.buttons["Resolve"])
        phone.see(phone.element(Self.outage))
    }

    @MainActor func testAcknowledgesAllCriticalAlertsAtOnce() throws {
        let phone = try signIn(to: "three_sites")
        phone.see(text: "71 devices are offline at 3 sites")
        phone.tap("Acknowledge all 3")
        // The app holds them back for some seconds, in which the user can change their mind.
        phone.waitUntil("all alerts are acknowledged") { (try? StubServer.count(of: "acknowledge")) == 3 }
        phone.seeNoLonger(phone.app.buttons["Acknowledge all 3"])
        phone.tap("Open alerts")
        phone.see(phone.app.segmentedControls.firstMatch)
        phone.seeNoLonger(phone.app.buttons["Acknowledge"])
    }

    @MainActor func testKeepsTheLastStateWithoutAnAnswer() throws {
        let phone = try signIn(to: "outage")
        phone.see(text: Self.outage)
        try StubServer.add(.init(path: StubServer.queries(of: "alerts"), status: 503))
        phone.pull(until: phone.labelled("No answer since "))
        phone.scroll(to: phone.saying("12 devices were offline at Porto"))

        let before = try StubServer.requests().count
        phone.tap("Try again")
        phone.waitForRequest("the state", after: before) { $0.path == "/api/query" }
        phone.see(phone.labelled("No answer since "))
    }

    @MainActor func testAUserWithoutDevicesAndAlertsBeginsWithTheCameras() throws {
        let phone = try signIn(to: "only_cameras")
        phone.scroll(to: phone.element("SITE01 entrance"))
        XCTAssertFalse(phone.app.buttons["Alerts"].exists || phone.app.buttons["Devices"].exists)
    }

    @MainActor private func signIn(to story: String) throws -> Phone {
        let phone = try Phone(self)
        try StubServer.tell(story)
        phone.signInFromStart()
        return phone
    }
}

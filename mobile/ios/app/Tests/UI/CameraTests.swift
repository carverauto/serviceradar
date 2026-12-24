import XCTest

/// The stub server sends no video, so a live camera gets as far as "Connecting".
final class CameraTests: XCTestCase {
    private let entrance = "SITE01 entrance"

    @MainActor func testPagesFiltersAndSearchesTheCameras() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        // Later, each pause in the typing or a refresh could send a query and take the failure.
        try StubServer.add(.init(path: StubServer.queries(of: "camera_sources"), status: 503, times: 1))
        phone.openTab("Cameras")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("cameras-failed")
        phone.tap("Try again")
        phone.see(text: entrance)
        phone.waitUntil("the still of the entrance") { phone.element(entrance).label.contains("Picture from ") }
        // The other one has no line for the time of a picture.
        let (tile, other) = (phone.element(entrance).frame, phone.element("SITE01 gate 02").frame)
        XCTAssertEqual(tile.minY, other.minY, accuracy: 1)
        XCTAssertEqual(tile.height, other.height, accuracy: 1)

        phone.tap("Availability")
        phone.tap("Not online")
        phone.seeNoLonger(phone.element(entrance))
        let offline = phone.see(text: "SITE01 gate 12")
        phone.waitUntil("why there is no still") {
            offline.label.contains("No picture. The agent of this camera is offline.")
        }
        phone.tap("Availability: Not online")
        phone.tap("Any")
        phone.see(text: entrance)
        phone.tap("Vendor")
        phone.tap("Example Corp")
        phone.seeNoLonger(phone.element(entrance))
        phone.see(text: "SITE01 gate 04")
        phone.tap("Vendor: Example Corp")
        phone.tap("Any")
        phone.see(text: entrance)
        phone.scroll(to: phone.element("SITE01 gate 24"))
        phone.waitForRequest("the second page") { $0.body?.cursor == "20" }

        // Last, because the keyboard stays over the list.
        let field = phone.scrollToSearchField()
        phone.write("gate 21", in: field)
        phone.seeNoLonger(phone.element("SITE01 gate 24"))
        phone.see(text: "SITE01 gate 21")
        phone.write("nothing like this", in: field)
        phone.see(text: "No cameras match.")
    }

    @MainActor func testClosesLiveViewWhenTheUserLeaves() throws {
        let phone = try openCameras()
        phone.see(text: entrance).tap()
        phone.see(text: "Connecting")
        phone.waitForLiveSession(1)
        phone.goBack()
        phone.waitForNoLiveSession("after going back")

        phone.see(text: entrance).tap()
        phone.waitForLiveSession(2)
        phone.leaveApp()
        phone.waitForNoLiveSession("in the background")
        phone.app.activate()
        phone.waitForLiveSession(3)

        phone.tap("Recordings")
        phone.waitForNoLiveSession("with the recordings")
        XCTAssertEqual(3, try StubServer.liveSessions().count)
    }

    @MainActor func testSaysWhyThereIsNoLivePicture() throws {
        let phone = try openCameras()
        phone.see(text: "SITE01 gate 02").tap()
        phone.see(text: "The agent of this camera is offline.")
        phone.goBack()

        try StubServer.add(.init(path: StubServer.live, status: 503, times: 1))
        phone.see(text: entrance).tap()
        phone.see(text: "The camera could not be opened.")
        phone.screenshot("camera-refused")
        phone.tap("Try again")
        phone.waitForLiveSession(1)
        phone.goBack()

        // The list still has it.
        phone.seeNoLonger(phone.app.buttons["Recordings"])
        try StubServer.removeCamera(StubServer.entrance)
        phone.element(entrance).tap()
        phone.see(textWith: "This camera was removed, so it has no live view.")
    }

    @MainActor func testKeepsStillsAndRecordingsWithoutLiveView() throws {
        let phone = try Phone(self)
        try StubServer.change(.init(available: false))
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.see(text: entrance).tap()
        phone.see(text: "Live view is turned off on this installation.")
        phone.see(textWith: "Picture from ")
        XCTAssertFalse(phone.app.buttons["Try again"].exists)
        phone.tap("Recordings")
        // Shortly after midnight today has none.
        phone.tap("Previous day")
        phone.see(text: "Timeline")
        XCTAssertTrue(try StubServer.liveSessions().isEmpty)
    }

    @MainActor func testLeavesTheScreenToThePictureOnItsSide() throws {
        let phone = try openCameras()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        phone.see(text: entrance).tap()
        phone.see(phone.app.buttons["Recordings"])
        XCUIDevice.shared.orientation = .landscapeLeft
        phone.seeNoLonger(phone.app.tabBars.firstMatch)
        XCUIDevice.shared.orientation = .portrait
        phone.see(phone.app.tabBars.firstMatch)
    }

    @MainActor private func openCameras() throws -> Phone {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.see(text: entrance)
        return phone
    }
}

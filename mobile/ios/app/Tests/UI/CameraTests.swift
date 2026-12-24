import XCTest

/// The stub server sends no video, so a live camera gets as far as "Connecting".
final class CameraTests: XCTestCase {
    private let entrance = "SITE01 entrance"

    @MainActor func testPagesFiltersAndSearchesTheCameras() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        // The first two ask for the numbers and for the list. Later, a refresh could take the failures.
        try StubServer.add(.init(path: StubServer.queries(of: "camera_sources"), status: 503, times: 2))
        phone.openTab("Cameras")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("cameras-failed")
        phone.tap("Try again")
        phone.see(text: "6 of 24 cameras are not online")
        phone.waitUntil("the still of the entrance") {
            let tile = phone.element(entrance)
            return tile.exists && tile.label.contains("Picture ")
        }

        phone.tap("Search")
        // Return closes the keyboard, which would stay over the list.
        phone.write("\n", in: phone.searchField)
        phone.tap("Availability")
        phone.tap("Not online")
        phone.seeNoLonger(phone.element(entrance))
        let offline = phone.see(text: "SITE01 gate 12")
        phone.waitUntil("why there is no still") {
            offline.exists && offline.label.contains("No picture. The agent of this camera is offline.")
        }
        phone.tap("Availability: Not online")
        phone.tap("Any")
        phone.see(text: entrance)
        phone.tap("Vendor")
        phone.tap("Example Corp")
        phone.seeNoLonger(phone.element(entrance))
        // One of them has no picture, and so another number of lines.
        let (left, right) = (phone.see(text: "SITE01 gate 02").frame, phone.see(text: "SITE01 gate 04").frame)
        XCTAssertEqual(left.minY, right.minY, accuracy: 1)
        XCTAssertEqual(left.height, right.height, accuracy: 1)
        phone.tap("Vendor: Example Corp")
        phone.tap("Any")
        phone.see(text: entrance)

        phone.write("gate\n", in: phone.searchField)
        phone.seeNoLonger(phone.element(entrance))
        phone.scroll(to: phone.element("SITE01 gate 24"))
        phone.waitForRequest("the second page") { $0.body?.cursor == "20" }
        phone.tap("Close search")
        // From the end of the list it leads back to the field.
        phone.tap("Search")
        phone.write("gate 21", in: phone.searchField)
        phone.see(text: "SITE01 gate 21")
        phone.seeNoLonger(phone.element("SITE01 gate 02"))
        phone.write("nothing like this", in: phone.searchField)
        phone.see(text: "No cameras match.")
    }

    @MainActor func testClosesLiveViewWhenTheUserLeaves() throws {
        let phone = try openCameras()
        phone.scroll(to: phone.element(entrance)).tap()
        phone.see(text: "Connecting")
        phone.waitForLiveSession(1)
        phone.goBack()
        phone.waitForNoLiveSession("after going back")

        phone.scroll(to: phone.element(entrance)).tap()
        phone.waitForLiveSession(2)
        phone.leaveApp()
        phone.waitForNoLiveSession("in the background")
        phone.app.activate()
        phone.waitForLiveSession(3)

        phone.tap("Previous day")
        phone.waitForNoLiveSession("with the recordings")
        XCTAssertEqual(3, try StubServer.liveSessions().count)
        phone.tap("Back to live")
        phone.waitForLiveSession(4)
    }

    @MainActor func testSaysWhyThereIsNoLivePicture() throws {
        let phone = try openCameras()
        phone.see(text: "SITE01 gate 02").tap()
        phone.see(text: "The agent of this camera is offline.")
        phone.goBack()

        try StubServer.add(.init(path: StubServer.live, status: 503, times: 1))
        phone.scroll(to: phone.element(entrance)).tap()
        phone.see(text: "The camera could not be opened.")
        // The sentence says it all.
        for word in ["Not opened", "Ended"] { XCTAssertFalse(phone.element(word).exists, word) }
        phone.screenshot("camera-refused")
        phone.tap("Try again")
        phone.waitForLiveSession(1)
        phone.goBack()

        // The list still has it.
        phone.seeNoLonger(phone.app.buttons["Previous day"])
        try StubServer.removeCamera(StubServer.entrance)
        phone.scroll(to: phone.element(entrance)).tap()
        phone.see(textWith: "This camera was removed, so it has no live view.")
    }

    @MainActor func testKeepsStillsAndRecordingsWithoutLiveView() throws {
        let phone = try Phone(self)
        try StubServer.change(.init(available: false))
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.scroll(to: phone.element(entrance)).tap()
        phone.see(text: "Live view is turned off on this installation.")
        phone.see(textWith: "Picture from ")
        XCTAssertFalse(phone.app.buttons["Try again"].exists)
        // Shortly after midnight today has none.
        phone.tap("Previous day")
        phone.see(text: "Timeline")
        XCTAssertTrue(try StubServer.liveSessions().isEmpty)
    }

    @MainActor func testLeavesTheScreenToThePicture() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let phone = try openCameras()
        phone.scroll(to: phone.element(entrance)).tap()
        phone.see(phone.app.buttons["Previous day"])
        phone.seeNoLonger(phone.app.tabBars.firstMatch)
        XCUIDevice.shared.orientation = .landscapeLeft
        // The day is only there while the phone stands.
        phone.seeNoLonger(phone.app.buttons["Previous day"])
        phone.seeNoLonger(phone.app.tabBars.firstMatch)
        XCUIDevice.shared.orientation = .portrait
        phone.see(phone.app.buttons["Previous day"])
        phone.goBack()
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

import XCTest

/// What only a tablet has room for.
final class TabletTests: XCTestCase {
    @MainActor func testKeepsTheCamerasNextToAnOpenOne() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.see(text: "SITE01 entrance").tap()
        phone.waitForLiveSession(1)
        phone.see(text: "SITE01 gate 03").tap()
        phone.waitUntil("the second camera instead of the first") {
            guard let sessions = try? StubServer.liveSessions(), sessions.count == 2 else { return false }
            return sessions[0].isClosed && sessions[1].isWatched
        }
        // One step, and not through the first camera.
        phone.tap("Close camera")
        phone.waitForNoLiveSession("after closing")
        phone.seeNoLonger(phone.app.buttons["Recordings"])
        phone.see(text: "SITE01 entrance")
    }
}

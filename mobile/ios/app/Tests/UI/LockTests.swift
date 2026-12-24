import XCTest

final class LockTests: XCTestCase {
    @MainActor func testHidesTheAppUntilItIsUnlocked() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        try switchLockOn(phone)

        // With a sheet over the app.
        try lockAndUnlock(phone) { phone.app.activate() }
        phone.see(text: "Current")
        phone.tap("Done")

        // With a question over a screen.
        phone.tap("Alerts")
        phone.see(text: "CPU usage is high on host01.example.com").tap()
        // The button comes with the answer to the last request of the screen.
        phone.tap("Resolve")
        phone.see(text: "Resolve this alert?")
        try lockAndUnlock(phone) { phone.app.activate() }
        phone.see(text: "Resolve this alert?")
        phone.answer("Cancel")
        phone.see(phone.app.buttons["Acknowledge"])

        // An app that starts anew.
        try lockAndUnlock(phone) { phone.app.launch() }
        phone.see(text: "SITE01 overview")

        phone.openAccountMenu("Switch installation")
        phone.chooseLock("Off")
        phone.tap("Done")
        phone.leaveApp()
        phone.app.activate()
        phone.see(text: "SITE01 overview")
        XCTAssertFalse(phone.isLocked)
    }

    /// The map has a network client of its own. It sends some requests, and the next ones when these have an answer.
    @MainActor func testALockedAppAsksForNoTilesOfAMap() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        try switchLockOn(phone)
        phone.tap("Done")
        try StubServer.add(.init(path: StubServer.tiles, hold: true))
        _ = phone.openMap("Terminal map", withPoint: .ok)
        // As many as it has under way at once. The map needs more tiles than that.
        phone.waitUntil("eight requests for tiles") { tiles().count >= 8 }

        let count = try lockAndUnlock(phone) {
            phone.app.activate()
            // With these answers, a map that knows nothing of the lock asks for the next tiles.
            try StubServer.release()
        }
        // MapLibre asks only once for a tile, whether it gets it or not. So the lock has kept all these requests.
        let underWay = tiles().prefix { $0.offset < count }.map(\.element)
        phone.waitUntil("the tiles that were under way, and the next ones") {
            Set(tiles().drop { $0.offset < count }.map(\.element)).isStrictSuperset(of: underWay)
        }

        phone.openTab("Home")
        phone.openAccountMenu("Switch installation")
        phone.chooseLock("Off")
    }

    /// The path of each request for a tile, with its place among all requests.
    private func tiles() -> [(offset: Int, element: String)] {
        ((try? StubServer.requests()) ?? []).map(\.path).enumerated().filter { $0.element.hasPrefix(StubServer.tiles) }
    }

    /// Ends in the list of installations.
    @MainActor private func switchLockOn(_ phone: Phone) throws {
        phone.openAccountMenu("Switch installation")
        let count = try StubServer.requests().count
        phone.chooseLock("Immediately")
        // The system's question covered the app, which asks this when it is in front again. If the app left at once,
        // a slow server could note the request so late that it seems to come from the locked app.
        phone.waitForRequest("what the user may do", after: count) { $0.path == StubServer.bootstrap }
    }

    /// Leaves the app and comes back to a locked one. Returns how many requests there were before.
    @discardableResult
    @MainActor private func lockAndUnlock(_ phone: Phone, comeBack: () throws -> Void) throws -> Int {
        phone.leaveApp()
        let count = try StubServer.requests().count
        try comeBack()
        phone.see(text: "ServiceRadar is locked")
        XCTAssertEqual([], try phone.texts().subtracting(Phone.lockTexts), "found in the locked app")
        phone.screenshot("locked")
        XCTAssertEqual(
            [], try StubServer.requests().dropFirst(count).map(\.path), "the locked app has asked the server")

        phone.unlock()
        // An app that comes back asks what the user may do. This one had to wait for the lock.
        phone.waitForRequest("what the user may do", after: count) { $0.path == StubServer.bootstrap }
        return count
    }
}

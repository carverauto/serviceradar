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

    /// The map has a network client of its own, and tries again and again.
    @MainActor func testALockedAppAsksForNoTilesOfAMap() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        try switchLockOn(phone)
        phone.tap("Done")
        try StubServer.add(.init(path: StubServer.tiles, status: 503))
        _ = phone.openMap("Terminal map", withPoint: .ok)
        // MapLibre waits longer after each failure. The next requests come 4 seconds after these.
        phone.waitUntil("the fifth request for a tile") {
            let tiles = ((try? StubServer.requests()) ?? []).map(\.path).filter { $0.hasPrefix(StubServer.tiles) }
            return Dictionary(grouping: tiles) { $0 }.values.contains { $0.count >= 5 }
        }

        let count = try lockAndUnlock(phone) { phone.app.activate() }
        phone.waitForRequest("a tile after the unlock", after: count) { $0.path.hasPrefix(StubServer.tiles) }

        phone.openTab("Home")
        phone.openAccountMenu("Switch installation")
        phone.chooseLock("Off")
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
    @MainActor private func lockAndUnlock(_ phone: Phone, comeBack: () -> Void) throws -> Int {
        phone.leaveApp()
        let count = try StubServer.requests().count
        comeBack()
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

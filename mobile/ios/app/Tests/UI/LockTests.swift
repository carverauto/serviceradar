import XCTest

final class LockTests: XCTestCase {
    @MainActor func testHidesTheAppUntilItIsUnlocked() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openAccountMenu("Switch installation")
        phone.chooseLock("Immediately")

        // With a sheet over the app.
        try lockAndUnlock(phone) { phone.app.activate() }
        phone.see(text: "Current")
        phone.tap("Done")

        // With a question over a screen.
        phone.tap("Alerts")
        phone.see(text: "CPU usage is high on host01.example.com").tap()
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

    /// Leaves the app and comes back to a locked one.
    @MainActor private func lockAndUnlock(_ phone: Phone, comeBack: () -> Void) throws {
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
    }
}

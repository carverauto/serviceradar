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
        XCTAssertEqual(look == .dark, phone.isDark)
        phone.screenshot("connect")
        phone.connect(to: StubServer.deadAddress)
        phone.see(textWith: "localhost:9 cannot be reached.")
        phone.screenshot("connect-refused")

        phone.connect(to: StubServer.address)
        phone.see(text: "Sign in to localhost:8443")
        phone.screenshot("sign-in")
        phone.signIn { phone.screenshot("browser") }

        phone.see(text: Phone.signedIn)
        phone.screenshot("signed-in")
        phone.openAccountMenu("Switch installation")
        phone.scroll(to: phone.app.buttons["App lock, Off"])
        phone.screenshot("app-lock")
    }
}

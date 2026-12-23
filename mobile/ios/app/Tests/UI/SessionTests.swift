import XCTest

final class SessionTests: XCTestCase {
    @MainActor func testSignsInWithTheBrowserAndOutAgain() throws {
        let phone = try Phone(self)
        phone.connect(to: StubServer.address)
        phone.see(text: "Sign in to localhost:8443")
        phone.signIn()
        phone.see(text: Phone.signedIn)

        phone.tap("Account")
        phone.see(text: "operator@example.com")
        phone.tap("Sign out")
        phone.see(text: "Sign in to localhost:8443")

        // The next sign-in must not depend on anything the first one left.
        phone.signIn()
        phone.see(text: Phone.signedIn)
    }

    @MainActor func testSaysThatTheSessionEndedAndSignsInAgain() throws {
        let phone = try Phone(self)
        phone.signInFromStart()

        XCUIDevice.shared.press(.home)
        try StubServer.reset()
        phone.app.activate()
        phone.see(textWith: "Your session ended.")
        phone.screenshot("session-ended")

        phone.signIn()
        phone.see(text: Phone.signedIn)
    }

    @MainActor func testStaysSignedInWhenTheAppStartsAgain() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.app.terminate()
        phone.app.launch()
        phone.see(text: Phone.signedIn)
    }
}

import XCTest

final class InstallationsTests: XCTestCase {
    @MainActor func testAddsSwitchesAndRemovesInstallations() throws {
        let phone = try Phone(self)
        phone.signInFromStart()

        phone.openAccountMenu("Add installation")
        phone.connect(to: StubServer.deadAddress)
        phone.see(textWith: "localhost:9 cannot be reached.")
        phone.connect(to: StubServer.otherAddress)
        phone.see(text: "Sign in to 127.0.0.1:8443")

        phone.tap("Installations")
        phone.see(text: "Current")
        phone.screenshot("installations")
        phone.see(text: StubServer.address).tap()
        phone.see(text: "SITE01 overview")

        phone.openAccountMenu("Switch installation")
        phone.removeInstallation(StubServer.otherAddress)
        phone.see(text: StubServer.address)
        phone.tap("Done")
        phone.see(text: "SITE01 overview")
    }
}

import XCTest

/// The links are only looked at: a tap would open pages on the internet.
final class AboutTests: XCTestCase {
    @MainActor func testLinksToTheMakerBeforeAndAfterTheSignIn() throws {
        let phone = try Phone(self)
        let connect = phone.see(phone.app.buttons["Connect"])
        for title in ["Privacy policy", "Support"] {
            XCTAssertTrue(phone.see(text: title).isHittable, "\(title) is not on the first screen")
        }
        let address = phone.app.textFields["Address of your installation"]
        address.tap()
        phone.waitUntil("the keyboard") { phone.app.keyboards.firstMatch.exists }
        phone.waitUntil("the address and the button above the keyboard") { address.isHittable && connect.isHittable }

        phone.signInFromStart()
        phone.openAccountMenu("About ServiceRadar")
        phone.see(phone.labelled("Version "))
        phone.see(text: "Privacy policy, serviceradar.cloud/privacy")
        phone.see(text: "Terms of service, serviceradar.cloud/tos")
        phone.see(text: "Support, serviceradar.cloud/company/support")
        phone.tap("Done")
        phone.seeHome()
    }

    /// There the first screen is longer than the phone.
    @MainActor func testKeepsTheLinksBelowTheButtonInTheLargestText() throws {
        let phone = try Phone(self, .largestText)
        let connect = phone.see(phone.app.buttons["Connect"])
        for title in ["Privacy policy", "Support"] {
            let link = phone.see(text: title)
            XCTAssertGreaterThanOrEqual(link.frame.minY, connect.frame.maxY)
            phone.scroll(to: link)
        }
    }
}

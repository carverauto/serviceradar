import XCTest

final class RecordingTests: XCTestCase {
    /// The stub server has a gap from 20 to 30 minutes past each hour.
    @MainActor func testPlaysUpToAGapAndGoesOnAfterIt() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.see(text: "SITE01 entrance").tap()
        phone.tap("Recordings")
        // A whole one, whatever the time is now.
        phone.tap("Previous day")
        phone.see(text: "Timeline")

        goToTime("12", "19", phone)
        phone.see(textWith: "12:19:00")
        phone.scroll(to: phone.app.buttons["Play"]).tap()
        // Only a player that plays gets from there to the gap. It takes a minute, so this waits in two steps.
        let goOn = phone.labelled("Go to 12:30")
        let halfWay = NSPredicate(format: "label MATCHES %@", "12:19:[345].*")
        phone.waitUntil("half a minute of the recording") {
            goOn.exists || phone.app.staticTexts.matching(halfWay).firstMatch.exists
        }
        phone.see(goOn)
        phone.screenshot("recordings-gap")
        phone.scroll(to: goOn).tap()
        phone.see(phone.app.buttons["Pause"])
        phone.see(textWith: "12:30:")

        phone.tap("Pause")
        phone.tap("Next recording")
        phone.see(textWith: "1:30:00")
        goToTime("3", "05", phone)
        phone.see(textWith: "3:05:00")
    }

    /// In the afternoon.
    @MainActor private func goToTime(_ hour: String, _ minute: String, _ phone: Phone) {
        phone.scroll(to: phone.app.buttons["Go to time"]).tap()
        let wheels = phone.app.pickerWheels
        phone.see(wheels.firstMatch)
        // Last, because the hours can change it.
        for (number, value) in [hour, minute, "PM"].enumerated() {
            wheels.element(boundBy: number).adjust(toPickerWheelValue: value)
        }
        phone.tap("OK")
        phone.seeNoLonger(wheels.firstMatch)
    }
}

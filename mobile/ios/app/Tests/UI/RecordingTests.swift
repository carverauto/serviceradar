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

        let places = placesOfButtons(phone)
        for place in places { XCTAssertEqual(places[0], place, accuracy: 1, "not in one line") }
        goToTime("12", "19", phone)
        phone.see(textWith: "12:19:00")
        for (before, now) in zip(places, placesOfButtons(phone)) {
            XCTAssertEqual(before, now, accuracy: 1, "the first time moved a button")
        }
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
        seeGreenBar(phone)
        phone.screenshot("recordings-playing")

        phone.tap("Pause")
        phone.tap("Next recording")
        phone.see(textWith: "1:30:00")
        seeGreenBar(phone)
        goToTime("3", "05", phone)
        phone.see(textWith: "3:05:00")
    }

    /// In the middle of what every camera of the stub server sees. The app's own green is darker.
    @MainActor private func seeGreenBar(_ phone: Phone) {
        phone.waitUntil("a picture of the recording") {
            phone.hasPixel(inMiddleOf: phone.element("Recording of SITE01 entrance")) { pixel in
                pixel[1] > 140 && pixel[0] < 60 && pixel[2] < 60
            }
        }
    }

    /// How far each one is below the choice of the day, however far the user has scrolled.
    @MainActor private func placesOfButtons(_ phone: Phone) -> [CGFloat] {
        let day = phone.see(phone.app.buttons["Previous day"]).frame.midY
        return ["Previous recording", "Play", "Next recording"].map {
            phone.see(phone.app.buttons[$0]).frame.midY - day
        }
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

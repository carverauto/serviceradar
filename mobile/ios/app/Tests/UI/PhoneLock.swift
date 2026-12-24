import XCTest

/// The app lock. The simulator has no passcode, so its Face ID answers the system.
extension Phone {
    /// All that a locked app may say. The first one is the name of the app itself.
    static let lockTexts: Set<String> = [
        "ServiceRadar", "ServiceRadar is locked", "Use your face, fingerprint or device passcode to go on.", "Unlock",
    ]

    var isLocked: Bool { app.buttons["Unlock"].exists }

    /// The row of the setting in the list of installations.
    private var lockRow: XCUIElement {
        app.cells.containing(NSPredicate(format: "label BEGINSWITH 'App lock'")).firstMatch
    }

    /// In the list of installations.
    func chooseLock(_ choice: String) {
        XCTAssertTrue(FaceID.enroll(), "the simulator did not take the notification that enrolls a face")
        let setting = lockRow.buttons.firstMatch
        scroll(to: setting).tap()
        tap(choice)
        let chosen = lockRow.descendants(matching: .any)
            .matching(NSPredicate(format: "label ENDSWITH %@ OR value == %@", choice, choice)).firstMatch
        showFace(until: "the setting of the app lock is \"\(choice)\" after a matching face") {
            if app.staticTexts["No device passcode"].exists {
                XCTFail("the system wants a passcode for the app lock, although the simulator has a face")
            }
            // While the system asks, a cover is over the setting.
            return chosen.exists && setting.isHittable
        }
    }

    func unlock() {
        let button = see(app.buttons["Unlock"])
        var askedAt = Date.now
        showFace(until: "a matching face opens the locked app") {
            guard button.exists else { return true }
            // The app asks by itself, but the system may have given up before the test came here.
            if askedAt.timeIntervalSinceNow < -15, button.isHittable {
                button.tap()
                askedAt = .now
            }
            return false
        }
    }

    /// Shows the face again and again, because nothing tells the test when the system looks for one.
    private func showFace(until what: String, _ isDone: () -> Bool) {
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // The system asks the first time whether the app may use Face ID.
        let allow = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["OK", "Allow"])).firstMatch
        waitUntil(what) {
            if isDone() { return true }
            if allow.exists { allow.tap() }
            FaceID.match()
            return false
        }
    }

    /// Everything that somebody can find in the app now, with a screen reader too.
    func texts() throws -> Set<String> {
        func texts(of element: any XCUIElementSnapshot) -> [String] {
            // They say how many pages there are, also for an empty screen.
            if element.label.contains("scroll bar") { return [] }
            return [element.label, element.value as? String ?? "", element.placeholderValue ?? ""]
                + element.children.flatMap { texts(of: $0) }
        }
        return Set(texts(of: try app.snapshot())).subtracting([""])
    }
}

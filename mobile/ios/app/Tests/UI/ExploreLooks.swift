import XCTest

/// The pictures of observability data, devices and cameras, and of the locked app.
extension LooksTests {
    /// Starts and ends in the menu of the tab Explore.
    @MainActor func observability(_ phone: Phone) {
        openList("Alerts", phone, picture: "alerts-search")
        phone.goBack()

        openList("Logs", phone, picture: "logs")
        phone.scroll(to: phone.element("Request 1 failed: connection refused")).tap()
        phone.scroll(to: phone.labelled("Message, "))
        phone.screenshot("log")
        phone.goBack()
        phone.goBack()

        openList("Events", phone, picture: "events")
        phone.goBack()

        openList("Traces", phone, picture: "traces")
        phone.scroll(to: phone.element("POST /orders/1")).tap()
        phone.scroll(to: phone.element("SELECT stock"))
        phone.screenshot("trace")
        phone.goBack()
        phone.goBack()

        openList("Metrics", phone, picture: "metrics")
        phone.goBack()
    }

    /// Starts in the menu of the tab Explore.
    @MainActor func queries(_ phone: Phone) {
        phone.openFromExplore("SRQL query")
        phone.writeQuery("in:logs sev")
        phone.see(phone.app.buttons["severity:"])
        phone.screenshot("query-editor")
        phone.writeQuery("in:nothing")
        phone.tap("Run")
        phone.scroll(to: phone.app.buttons["Edit query"])
        phone.screenshot("query-refused")
        phone.tap("Edit query")
        phone.writeQuery("in:logs stats:\"count() as total by severity\"")
        phone.tap("Save")
        phone.write("Logs by severity", in: phone.app.alerts.textFields.firstMatch)
        phone.screenshot("save-query")
        phone.answer("Save")
        phone.tap("Run")
        phone.scroll(to: phone.element("INFO, total: 30"))
        phone.screenshot("query-result")
        phone.goBack()
        phone.goBack()

        phone.openFromExplore("Saved queries")
        phone.see(text: "Logs by severity")
        phone.screenshot("saved-queries")
    }

    @MainActor func devices(_ phone: Phone) {
        phone.openTab("Devices")
        seeList(phone)
        phone.screenshot("devices")
        phone.scroll(to: phone.element("host01.example.com")).tap()
        phone.see(phone.labelled("Online for "))
        phone.screenshot("device")
        phone.scroll(to: phone.labelled("Line chart from "))
        phone.screenshot("device-charts")
        phone.scroll(to: phone.element("eth01"))
        phone.screenshot("device-interfaces")
        phone.element("eth01").tap()
        phone.scroll(to: phone.labelled("Line chart from "))
        phone.screenshot("interface")
    }

    @MainActor func cameras(_ phone: Phone) {
        phone.openTab("Cameras")
        let entrance = phone.element("SITE01 entrance")
        phone.waitUntil("the stills are there") { entrance.exists && entrance.label.contains("Picture from ") }
        phone.screenshot("cameras")
        phone.scroll(to: entrance).tap()
        phone.see(text: "Connecting")
        phone.screenshot("camera")
        phone.scroll(to: phone.app.buttons["Recordings"]).tap()
        phone.scroll(to: phone.app.buttons["Previous day"]).tap()
        phone.scroll(to: phone.element("Timeline"))
        phone.scroll(to: phone.app.buttons["Next recording"]).tap()
        phone.screenshot("recordings")
        let width = phone.app.windows.firstMatch.frame.width
        for name in [
            "Live", "Recordings", "Previous day", "Next day", "Timeline", "Previous recording", "Next recording",
        ] {
            let frame = phone.element(name).frame
            XCTAssertTrue(frame.minX >= 0 && frame.maxX <= width, "\(name) leaves the screen: \(frame)")
        }
    }

    /// Last, so that all other pictures are there when the lock does not open.
    @MainActor func lock(_ phone: Phone) {
        phone.openAccountMenu("Switch installation")
        phone.chooseLock("Immediately")
        phone.screenshot("app-lock")
        phone.leaveApp()
        phone.app.activate()
        phone.see(text: "ServiceRadar is locked")
        phone.screenshot("locked")
        phone.unlock()
        phone.chooseLock("Off")
    }

    @MainActor private func openList(_ name: String, _ phone: Phone, picture: String) {
        phone.openFromExplore(name)
        seeList(phone)
        phone.screenshot(picture)
    }

    /// With large text its first row can be below the screen.
    @MainActor private func seeList(_ phone: Phone) {
        phone.see(phone.app.buttons["Edit query"])
        phone.seeNoLonger(phone.element("Loading"))
    }
}

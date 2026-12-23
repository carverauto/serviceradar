import XCTest

final class QueryTests: XCTestCase {
    @MainActor func testRunsQueriesAndSaysWhatIsWrong() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.openFromObserve("SRQL query")
        let editor = phone.app.textViews["Query"]

        // The editor offers the words that fit.
        phone.writeQuery("in:logs sev")
        phone.tap("severity:")
        phone.tap("severity:error")
        phone.waitUntil("the editor has the query") { editor.value as? String == "in:logs severity:error" }
        phone.tap("Run")
        phone.see(text: "Custom query")
        phone.see(text: "Request 1 failed: connection refused")
        XCTAssertFalse(phone.element("Request 3 was answered").exists)
        phone.tap("Reset filters")
        phone.see(text: "Request 3 was answered")
        phone.goBack()

        phone.writeQuery("severity:error")
        phone.tap("Run")
        phone.see(textWith: "Start with what to search, for example in:logs.")
        phone.writeQuery("in:nothing")
        phone.tap("Run")
        phone.see(textWith: "invalid request: unsupported entity 'nothing'")
        phone.tap("Edit query")

        // Also shows that the keyboard leaves the quotes as they are.
        phone.writeQuery("in:logs stats:\"count() as total by severity\"")
        phone.tap("Run")
        phone.see(text: "INFO, total: 30")
        phone.see(text: "ERROR, total: 15")
        phone.goBack()
        phone.writeQuery("in:flows")
        phone.tap("Run")
        phone.see(textWith: "This needs StarRocks on this installation.")
    }

    @MainActor func testSavesRenamesAndDeletesAQuery() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.openFromObserve("SRQL query")
        let name = phone.app.alerts.textFields.firstMatch
        phone.writeQuery("in:devices availability:unavailable")
        phone.tap("Save")
        phone.write("Hosts", in: name)
        phone.answer("Save")

        phone.writeQuery("in:devices availability:unknown")
        phone.tap("Save")
        phone.write("Hosts", in: name)
        // The next question follows at once.
        phone.see(phone.app.alerts.buttons["Save"]).tap()
        phone.see(text: "Replace the saved query \"Hosts\"?")
        phone.answer("Replace")
        phone.goBack()

        phone.openFromObserve("Saved queries")
        phone.see(text: "Hosts, in:devices availability:unknown").swipeLeft()
        XCTAssertFalse(phone.element("Hosts, in:devices availability:unavailable").exists)
        phone.tap("Rename")
        phone.write("Unknown hosts", in: name)
        phone.answer("Rename")
        phone.see(text: "Unknown hosts, in:devices availability:unknown")
        phone.seeNoLonger(phone.element("Hosts"))

        phone.element("Unknown hosts").tap()
        phone.see(text: "host03.example.com")
        XCTAssertFalse(phone.element("host01.example.com").exists)
        phone.goBack()

        phone.see(text: "Unknown hosts").swipeLeft()
        phone.tap("Delete")
        phone.see(text: "Delete the saved query \"Unknown hosts\"?")
        phone.answer("Delete")
        phone.see(textWith: "No saved queries yet.")
    }
}

import XCTest

final class ObserveTests: XCTestCase {
    @MainActor func testFiltersLogsAndOpensTheTraceOfOne() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Explore")
        phone.scroll(to: phone.app.buttons["SRQL query"])
        // This installation keeps none.
        XCTAssertFalse(phone.app.buttons["Flows"].exists)
        phone.openFromExplore("Logs")
        phone.see(text: "Request 3 was answered")
        phone.tap("Severity")
        phone.tap("Errors")
        phone.see(phone.app.buttons["Severity: Errors"])
        phone.seeNoLonger(phone.element("Request 3 was answered"))
        phone.see(text: "Request 1 failed: connection refused").tap()
        let message = phone.see(phone.labelled("Message, Request 1 failed: connection refused"))
        // The list shows only the first line.
        XCTAssertTrue(message.label.contains("while calling 192.0.2.20:8443"))
        phone.see(text: "Service, checkout-api")

        phone.scroll(to: phone.app.buttons["Open trace"]).tap()
        phone.scroll(to: phone.element("SELECT stock")).tap()
        phone.see(phone.labelled("Parent span, "))
        phone.tap("OK")
        phone.scroll(to: phone.app.buttons["Logs of this trace"]).tap()
        phone.see(phone.labelled("Remove Trace: a0000"))
        phone.see(text: "Request 1 failed: connection refused")

        phone.goBack()
        phone.see(phone.app.buttons["Logs of this trace"])
        phone.goBack()
        phone.see(phone.app.buttons["Open trace"])
        phone.goBack()
        phone.see(phone.app.buttons["Severity: Errors"])
    }

    @MainActor func testShowsEventsTracesAndMetrics() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Explore")
        phone.openFromExplore("Events")
        phone.see(text: "Configuration changed on host02.example.com")
        phone.tap("Severity")
        phone.tap("High and above")
        phone.seeNoLonger(phone.element("Configuration changed on host02.example.com"))
        phone.see(text: "Login failed on host01.example.com").tap()
        phone.see(text: "Status, Failure")
        phone.goBack()
        phone.see(phone.app.buttons["Severity: High and above"])
        phone.goBack()

        phone.openFromExplore("Traces")
        phone.see(text: "POST /orders/2")
        phone.tap("Errors")
        phone.tap("With errors")
        phone.seeNoLonger(phone.element("POST /orders/2"))
        phone.see(text: "POST /orders/1, 1 error")
        phone.goBack()

        phone.openFromExplore("Metrics")
        phone.see(text: "POST /orders/1")
        phone.tap("Speed")
        phone.tap("Slow only")
        phone.seeNoLonger(phone.element("POST /orders/1"))
        phone.see(text: "POST /orders/2")
    }

    @MainActor func testShowsFlowsWhereThereIsStarRocks() throws {
        let phone = try Phone(self)
        try StubServer.addStarRocks()
        phone.signInFromStart()
        phone.openTab("Explore")
        phone.openFromExplore("Flows")
        phone.see(text: "192.0.2.1:50001 to 198.51.100.7:443")
        phone.screenshot("flows")

        phone.tap("Direction")
        phone.tap("Inbound")
        phone.seeNoLonger(phone.element("192.0.2.1:50001 to 198.51.100.7:443"))
        phone.see(text: "198.51.100.8:50002 to 192.0.2.2:443").tap()
        phone.see(text: "Direction, inbound")
        phone.scroll(to: phone.element("Process, orders-api"))
        phone.scroll(to: phone.app.buttons["Open device"]).tap()
        phone.scroll(to: phone.element("Name, Router 2"))
    }

    @MainActor func testAFailedPageOfAListCanBeTriedAgain() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Explore")
        // Before the list opens, which can ask for its second page at once.
        try StubServer.add(.init(path: StubServer.queries(of: "logs", cursor: "20"), status: 503, times: 1))
        phone.openFromExplore("Logs")
        phone.see(text: "Request 1 failed: connection refused")

        // The rows stay, and above them the user learns why there are no more.
        let again = phone.app.buttons["Try again"]
        for _ in 0..<40 where !again.exists { phone.swipe(from: 0.7, to: 0.4) }
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("next-page-failed")
        // On iOS 27 it is not "hittable", though a finger gets there.
        again.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        phone.scroll(to: phone.element("Request 21 failed: connection refused"))
        XCTAssertEqual(2, try StubServer.requests().filter { $0.body?.cursor == "20" }.count)
    }
}

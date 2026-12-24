import XCTest

final class AlertTests: XCTestCase {
    @MainActor func testSnoozesAcknowledgesAndResolvesAnAlert() throws {
        let phone = try Phone(self)
        let first = "CPU usage is high on host01.example.com"
        phone.signInFromStart()
        // The bell on Home.
        phone.tap("Alerts")
        phone.see(phone.app.buttons["Status: Open"])
        phone.see(text: first).tap()
        phone.tap("Acknowledge")
        phone.see(text: "Acknowledged.")
        phone.seeNoLonger(phone.app.buttons["Snooze"])

        // The server gets it only when the user says so again.
        try StubServer.add(.init(path: StubServer.action("resolve", onAlert: 1), status: 503, times: 1))
        phone.tap("Resolve")
        phone.see(text: "Resolve this alert?")
        phone.answer("Resolve")
        phone.see(textWith: "Not resolved. localhost:8443 cannot answer right now. Try again in a moment.")
        phone.tap("Resolve")
        phone.answer("Resolve")
        phone.see(text: "Resolved.")
        phone.seeNoLonger(phone.app.buttons["Resolve"])
        phone.scroll(to: phone.labelled("Acknowledged, by operator@example.com"))
        phone.goBack()

        // It leaves the list with the next refresh, which can also come by itself.
        phone.see(phone.app.buttons["Status: Open"])
        phone.swipe(from: 0.45, to: 0.85)
        phone.seeNoLonger(phone.element(first))
        phone.see(text: "Disk is almost full on host02.example.com").tap()
        phone.tap("Clear snooze")
        phone.see(text: "The snooze was cleared.")
        phone.tap("Snooze")
        phone.tap("1 hour")
        phone.see(phone.labelled("Snoozed until "))
        phone.see(phone.app.buttons["Clear snooze"])
        let snooze = StubServer.action("snooze", onAlert: 2)
        XCTAssertEqual(["1h"], try StubServer.requests().filter { $0.path == snooze }.map(\.body?.duration))
        phone.goBack()

        phone.tap("Status: Open")
        phone.tap("Resolved")
        phone.see(phone.app.buttons["Status: Resolved"])
        phone.see(text: first)
    }
}

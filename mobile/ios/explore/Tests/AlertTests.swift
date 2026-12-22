import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

@Suite struct AlertTests {
    private func change(_ name: String) throws -> AlertChange { try AlertChange(document: contract(name)) }

    private func refused(_ status: String, _ more: SRQLRow = [:]) throws -> AlertChange {
        let row = JSONValue.object(more.merging(["status": .string(status)]) { $1 }).json
        return try AlertChange(document: Data(#"{"applied":false,"alert":\#(row)}"#.utf8))
    }

    @Test(
        arguments: [
            ("pending", nil, ["Acknowledge", "Snooze", "Resolve"]),
            ("escalated", "2026-06-12T12:00:01Z", ["Acknowledge", "Snooze", "Resolve", "Clear snooze"]),
            ("escalated", "2026-06-12T12:00:00Z", ["Acknowledge", "Snooze", "Resolve"]),
            ("acknowledged", "2026-06-12T13:00:00Z", ["Resolve"]), ("resolved", nil, []), ("suppressed", nil, []),
            ("added_later", nil, []),
        ] as [(String, String?, [String])])
    func offersWhatTheServerAccepts(status: String, snoozed: String?, labels: [String]) {
        let alert = Alert([
            "status": .string(status), "snooze_until": snoozed.map(JSONValue.string) ?? .null,
        ])
        #expect(alert.actions(now: context.now).map(\.label) == labels)
    }

    @Test func theAnswerSaysWhatBecameOfTheAction() throws {
        #expect(try change("alert_acknowledged").message(for: .acknowledge, context) == "Acknowledged.")
        #expect(try change("alert_acknowledged").message(for: .resolve, context) == "Resolved.")
        #expect(
            try change("alert_snoozed").message(for: .snooze(.hour), context)
                == "Snoozed until \(at("2026-06-12T13:00:00Z")).")
        #expect(try change("alert_snoozed").message(for: .unsnooze, context) == "The snooze was cleared.")

        // Another user was faster.
        #expect(
            try change("alert_already_acknowledged").message(for: .acknowledge, context)
                == "Already acknowledged by other.operator@example.com, \(at("2026-06-12T12:00:00Z")).")
        #expect(try refused("resolved").message(for: .resolve, context) == "Already resolved.")
        #expect(
            try refused("resolved", ["resolved_by": .string("a@example.com")]).message(for: .snooze(.day), context)
                == "Already resolved by a@example.com.")
        #expect(
            try refused("suppressed").message(for: .resolve, context) == "Nothing was changed. The alert is Suppressed."
        )
        #expect(try refused("pending").message(for: .unsnooze, context) == "The alert is not snoozed.")
    }

    @Test(
        arguments: [
            (
                .acknowledge, .offline,
                "Not acknowledged. SITE01 cannot be reached. The app does not send it later, so try again when you are connected."
            ),
            (.unsnooze, .serverUnavailable(retryAfter: 5), "The snooze was not cleared. Reason."),
            (.snooze(.hour), .rejected(reason: nil), "Not snoozed. Reason."),
            (.resolve, .unexpected(status: nil), "Not resolved. Reason."),
            (.resolve, .forbidden, "Your account may not change alerts. Ask an administrator of SITE01 for access."),
            (.resolve, .notFound, "Reason."),
        ] as [(AlertAction, APIError, String)])
    func aFailureSaysThatNothingWasDone(action: AlertAction, error: APIError, text: String) {
        #expect(action.failure(error, name: "SITE01", reason: "Reason.") == text)
    }

    @Test func theDetailsNameWhoDidIt() throws {
        let alert = try change("alert_acknowledged").alert
        let details = alert.details(context)
        let values = Dictionary(uniqueKeysWithValues: details.fields.map { ($0.label, $0.value) })
        #expect(values["Acknowledged"] == "by operator@example.com, \(at("2026-06-12T12:00:00Z"))")
        #expect(values["Threshold"] == "greater_than 90" && values["Resolved"] == nil)
        #expect(details.webPath == "/alerts/00000000-0000-4000-8000-0000000000e1")
        #expect(details.deviceUID == "sr:00000000-0000-4000-8000-0000000000d1")
    }
}

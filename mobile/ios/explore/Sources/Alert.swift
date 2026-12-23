import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// An alert, from a query or from the answer to a change of it. Both have the same names.
public struct Alert: Equatable, Sendable {
    /// Can be newer than this app.
    public enum Status: Equatable, Sendable {
        case pending, escalated, acknowledged, resolved, suppressed
        case other(String?)

        init(_ word: String?) {
            self =
                switch word {
                case "pending": .pending
                case "escalated": .escalated
                case "acknowledged": .acknowledged
                case "resolved": .resolved
                case "suppressed": .suppressed
                default: .other(word)
                }
        }

        var word: String {
            switch self {
            case .pending: "Pending"
            case .escalated: "Escalated"
            case .acknowledged: "Acknowledged"
            case .resolved: "Resolved"
            case .suppressed: "Suppressed"
            case .other(let word): word ?? "Unknown"
            }
        }
    }

    public let row: SRQLRow

    public init(_ row: SRQLRow) { self.row = row }

    public var id: String? { row.text("id") }
    public var title: String { row.text("title") ?? noValue }
    public var status: Status { Status(row.text("status")) }
    public var deviceUID: String? { row.text("device_uid") }

    /// An older row of the same alert with everything this one says.
    public func merged(into older: SRQLRow) -> SRQLRow { older.merging(row) { _, new in new } }

    var isOpen: Bool { status == .pending || status == .escalated }

    /// Until when nobody is told about it. Nil when it is not snoozed.
    public func snoozedUntil(now: Date) -> Date? {
        guard isOpen, let end = row.time("snooze_until"), end > now else { return nil }
        return end
    }

    /// The buttons to show, for a user who may use them. The most useful one is the first.
    public func actions(now: Date) -> [AlertAction.Kind] {
        switch status {
        case .pending, .escalated:
            isSnoozed(at: now) ? [.unsnooze, .resolve, .acknowledge, .snooze] : [.acknowledge, .snooze, .resolve]
        case .acknowledged: [.resolve]
        case .resolved, .suppressed, .other: []
        }
    }
}

extension Alert {
    func statusWord(_ context: RowContext) -> String {
        snoozedUntil(now: context.now).map { "Snoozed until \(context.moment($0))" } ?? status.word
    }

    var severity: Mark {
        switch row.text("severity") {
        case "emergency": Mark(.critical, "Emergency")
        case "critical": Mark(.critical, "Critical")
        case "warning": Mark(.warning, "Warning")
        case "info": Mark(nil, "Info")
        case nil: .unknown
        case let word?: Mark(nil, word)
        }
    }

    func view(_ context: RowContext) -> RowView {
        RowView(title, [context.time("triggered_at", of: row), statusWord(context)], mark: severity)
    }

    /// Everything there is to say about it below its title.
    public func details(_ context: RowContext) -> RecordView {
        var fields = FieldList(row, context)
        fields.add("Description", field: "description")
        fields.add("Triggered", time: "triggered_at")
        fields.add("Metric", field: "metric_name")
        fields.add("Value", field: "metric_value")
        fields.add(
            "Threshold",
            row.text("threshold_value").map { [row.text("comparison"), $0].compactMap(\.self).joined(separator: " ") })
        fields.add("Source", field: "source_type")
        fields.add("Agent", field: "agent_uid")
        fields.add("Escalated", time: "escalated_at")
        fields.add("Reason", field: "escalation_reason")
        fields.add("Acknowledged", person("acknowledged", context))
        fields.add("Resolved", person("resolved", context))
        fields.add("Note", field: "resolution_note")
        fields.add("Alert ID", field: "id")
        return RecordView(
            title: title, summary: view(context), fields: fields.fields,
            webPath: id.flatMap { webPagePath("/alerts", $0) },
            deviceUID: deviceUID)
    }

    /// Who did it and when, as in "by operator@example.com, 4 May 2026 at 12:20". Nil when neither is known.
    func person(_ action: String, _ context: RowContext) -> String? {
        let parts = [
            row.text("\(action)_by").map { "by \($0)" }, context.time("\(action)_at", of: row),
        ].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

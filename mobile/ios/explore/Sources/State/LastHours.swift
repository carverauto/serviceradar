import Foundation
import ServiceRadarDrawing

/// An alert of the last 12 hours, or what the user did about it.
public struct HourLine: Equatable, Identifiable, Sendable {
    public let id: String
    public let at: Date
    public let alert: Alert
    public let title: String
    public let detail: String
    public let mark: EventMark

    /// The newest first. An alert stands where it ended, and an open one where it was raised. Nil when the server did
    /// not give them.
    public static func last(_ state: InstallationState, _ context: RowContext) -> [HourLine]? {
        guard let home = state.home, state.access.hasAlerts else { return [] }
        guard let all = home.lastAlerts else { return nil }
        let (me, now) = (state.access.email, context.now)
        func isIn(_ line: HourLine) -> Bool { now.timeIntervalSince(line.at) <= 12 * 3600 }
        let alerts = Array(all.compactMap { line($0, me, context) }.filter(isIn).sorted { $0.at > $1.at }.prefix(12))
        let isCut = alerts.count == 12
        let own = all.compactMap { acknowledged($0, by: me) }
            .filter { isIn($0) && (!isCut || $0.at >= alerts[11].at) }
        return (own + alerts).enumerated().sorted { ($1.element.at, $0.offset) < ($0.element.at, $1.offset) }
            .map(\.element)
    }

    private static func line(_ alert: Alert, _ me: String?, _ context: RowContext) -> HourLine? {
        guard let id = alert.id, let raised = alert.raisedAt else { return nil }
        if alert.status == .resolved, let end = alert.resolvedAt {
            return HourLine(
                id: id, at: end, alert: alert, title: alert.title,
                detail: "Resolved after \(lengthText(from: raised, to: end))",
                mark: .over(max(0, end.timeIntervalSince(raised))))
        }
        guard alert.isUnresolved else { return nil }
        let detail: String
        if alert.status == .acknowledged {
            detail = alert.acknowledgedBy.map { "Acknowledged by \($0 == me ? "you" : $0)" } ?? "Acknowledged"
        } else if let end = alert.snoozedUntil(now: context.now) {
            detail = "Snoozed until \(context.moment(end))"
        } else {
            detail = "Not acknowledged, for \(lengthText(from: raised, to: context.now))"
        }
        let mark: EventMark =
            switch alert.level {
            case .critical: .open(.critical)
            case .warning: .open(.warning)
            case .info: .action
            }
        return HourLine(id: id, at: raised, alert: alert, title: alert.title, detail: detail, mark: mark)
    }

    private static func acknowledged(_ alert: Alert, by me: String?) -> HourLine? {
        guard let me, let id = alert.id, alert.acknowledgedBy == me, let at = alert.acknowledgedAt else { return nil }
        let length = alert.raisedAt.map { ", after \(lengthText(from: $0, to: at))" } ?? ""
        return HourLine(
            id: "\(id) own", at: at, alert: alert, title: "You acknowledged an alert", detail: alert.title + length,
            mark: .action)
    }
}

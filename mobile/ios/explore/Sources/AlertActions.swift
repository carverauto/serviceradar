import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

public enum SnoozeTime: String, CaseIterable, Encodable, Sendable {
    case quarter = "15m"
    case hour = "1h"
    case fourHours = "4h"
    case day = "24h"

    public var label: String {
        switch self {
        case .quarter: "15 minutes"
        case .hour: "1 hour"
        case .fourHours: "4 hours"
        case .day: "24 hours"
        }
    }

    public var length: TimeInterval {
        switch self {
        case .quarter: 900
        case .hour: 3600
        case .fourHours: 14_400
        case .day: 86_400
        }
    }
}

/// What a user can do with an alert.
public enum AlertAction: Hashable, Sendable {
    /// The buttons.
    public enum Kind: String, Sendable {
        case acknowledge, snooze, unsnooze, resolve

        public var label: String {
            switch self {
            case .acknowledge: "Acknowledge"
            case .snooze: "Snooze"
            case .unsnooze: "End snooze"
            case .resolve: "Resolve"
            }
        }
    }

    case acknowledge
    case snooze(SnoozeTime)
    case unsnooze
    case resolve

    var kind: Kind {
        switch self {
        case .acknowledge: .acknowledge
        case .snooze: .snooze
        case .unsnooze: .unsnooze
        case .resolve: .resolve
        }
    }
}

/// The answer to an action: the alert as the server has it now, and whether the action changed it.
public struct AlertChange: ServerDocument, Equatable {
    public let applied: Bool
    public let alert: Alert

    private enum CodingKeys: CodingKey { case applied, alert }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        applied = try container.decode(Bool.self, forKey: .applied)
        alert = Alert(try container.decode(SRQLRow.self, forKey: .alert))
    }
}

/// Changes alerts. Nothing is kept for later: a request that fails has to be made again by the user.
public struct AlertsAPI: Sendable {
    private let requests: Requests

    public init(_ requests: Requests) { self.requests = requests }

    public func change(_ id: String, _ action: AlertAction) async throws(APIError) -> AlertChange {
        let path = try "/api/mobile/v1/alerts/\(Requests.segment(id))/\(action.kind.rawValue)"
        var body: [String: SnoozeTime] = [:]
        if case .snooze(let duration) = action { body["duration"] = duration }
        return try AlertChange(document: await requests.post(path, json: body))
    }
}

extension AlertChange {
    /// What the user reads after the action.
    public func message(for action: AlertAction, _ context: RowContext) -> String {
        guard applied else { return refusal(of: action, context) }
        return switch action {
        case .acknowledge: "Acknowledged."
        // Not by the clock of the device, which can be wrong.
        case .snooze: alert.row.time("snooze_until").map { "Snoozed until \(context.moment($0))." } ?? "Snoozed."
        case .unsnooze: "The snooze was ended."
        case .resolve: "Resolved."
        }
    }

    private func refusal(of action: AlertAction, _ context: RowContext) -> String {
        func already(_ word: String, _ name: String) -> String {
            "Already \(word)\(alert.person(name, context).map { " \($0)" } ?? "")."
        }
        return switch alert.status {
        case .acknowledged: already("acknowledged", "acknowledged")
        case .resolved: already("resolved", "resolved")
        default:
            action == .unsnooze
                ? "The alert is not snoozed."
                : "Nothing was changed. The alert is \(alert.statusWord(context))."
        }
    }
}

extension AlertAction {
    /// What the user reads when the server did not answer the action. `name` is the installation's, and
    /// `reason` tells why.
    public func failure(_ error: APIError, name: String, reason: String) -> String {
        switch error {
        case .forbidden: "Your account may not change alerts. Ask an administrator of \(name) for access."
        case .notFound: reason
        case .offline:
            "\(notDone) \(name) cannot be reached. The app does not send it later, so try again when you are connected."
        default: "\(notDone) \(reason)"
        }
    }

    private var notDone: String {
        switch self {
        case .acknowledge: "Not acknowledged."
        case .snooze: "Not snoozed."
        case .unsnooze: "The snooze was not ended."
        case .resolve: "Not resolved."
        }
    }
}

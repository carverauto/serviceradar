/// What the user can do about an alert.
public enum AlertAnswer: Equatable, Sendable, CaseIterable {
    case acknowledge, snooze, endSnooze, resolve

    public var title: String {
        switch self {
        case .acknowledge: "Acknowledge"
        case .snooze: "Snooze"
        case .endSnooze: "End snooze"
        case .resolve: "Resolve"
        }
    }
}

/// Which buttons the bar below an alert has. The others are in its menu.
public enum AlertStage: Equatable, Sendable {
    case open, acknowledged, snoozed

    public var answers: [AlertAnswer] {
        switch self {
        case .open: [.acknowledge, .snooze]
        // The server snoozes only an alert that nobody has.
        case .acknowledged: [.resolve]
        case .snoozed: [.endSnooze, .resolve]
        }
    }
}

/// How a line in the list of alerts looks at its front.
public enum AlertSign: Equatable, Sendable, CaseIterable {
    case critical, warning, info, snoozed, resolved

    public var word: String {
        switch self {
        case .critical: "Critical"
        case .warning: "Warning"
        case .info: "Info"
        case .snoozed: "Snoozed"
        case .resolved: "Resolved"
        }
    }
}

/// "Acknowledging 3 alerts in 4 s". The server gets them when the time is up. The short text is for the largest text
/// sizes, where a word of the long one does not fit in a line.
public func undoText(alerts: Int, seconds: Int, isShort: Bool = false) -> String {
    isShort
        ? "Sending in \(seconds) s" : "Acknowledging \(alerts == 1 ? "1 alert" : "\(alerts) alerts") in \(seconds) s"
}

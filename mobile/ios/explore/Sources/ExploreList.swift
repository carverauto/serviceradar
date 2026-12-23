import ServiceRadarDashboards

/// A list of things on the installation that the user can filter.
public enum ExploreList: String, CaseIterable, Sendable {
    case devices, logs, events, traces, metrics, flows, alerts

    public var title: String {
        switch self {
        case .devices: "Devices"
        case .logs: "Logs"
        case .events: "Events"
        case .traces: "Traces"
        case .metrics: "Metrics"
        case .flows: "Flows"
        case .alerts: "Alerts"
        }
    }

    /// The name after `in:`.
    var entity: String {
        switch self {
        case .traces: "otel_trace_summaries"
        case .metrics: "otel_metrics"
        default: rawValue
        }
    }

    /// Alerts of the same second keep their order only with exactly this text.
    var sort: String {
        switch self {
        // Offline, then unknown, then online.
        case .devices: "sort:is_available:asc,availability:asc,hostname:asc"
        case .alerts: "sort:triggered_at:desc,id:desc"
        case .logs, .traces, .metrics: "sort:timestamp:desc"
        case .events, .flows: "sort:time:desc"
        }
    }

    /// Nil when the list has no time range.
    var defaultTime: TimeRange? {
        switch self {
        case .devices: nil
        case .alerts: .last7Days
        case .logs, .events, .traces, .metrics: .last24Hours
        case .flows: .lastHour
        }
    }

    /// A row with large documents makes an answer long, and the app takes 8 MiB at most.
    public var pageSize: Int {
        switch self {
        case .logs, .events, .alerts: 50
        case .devices, .traces, .metrics, .flows: 100
        }
    }

    /// What a link from another screen can narrow the list to.
    var scopes: Set<String> {
        switch self {
        case .alerts, .events: ["device_uid"]
        case .logs: ["device_id", "trace_id"]
        case .flows: ["device_id"]
        case .devices, .traces, .metrics: []
        }
    }

    /// What to say about a list without rows.
    public var emptyText: String { "No \(rawValue) match." }

    /// The list that can show the answer to a query. Nil when the answer does not have the rows of a list.
    public static func of(_ text: String) -> Self? {
        guard let entity = SRQLText.entity(text), !SRQLText.isSummary(text) else { return nil }
        return allCases.first { $0.entity == entity }
    }
}

/// Filters of which the user chooses one at most. The app shows them as one menu.
public struct ChipGroup: Equatable, Sendable {
    public struct Choice: Equatable, Sendable {
        public let title: String
        /// Belong together. A sort order takes the place of the one the list has.
        let tokens: [String]

        init(_ title: String, _ tokens: String...) {
            self.title = title
            self.tokens = tokens
        }

        var isOrder: Bool { tokens.contains { $0.hasPrefix("sort:") } }
    }

    /// Unique in its list.
    public let title: String
    public let choices: [Choice]
    /// What the menu calls no choice.
    public let none: String

    init(_ title: String, _ choices: Choice..., none: String = "Any") {
        self.title = title
        self.choices = choices
        self.none = none
    }

    /// For a list with a query of its own.
    public init(_ title: String, titles: [String], none: String = "Any") {
        self.title = title
        choices = titles.map { Choice($0) }
        self.none = none
    }
}

extension ExploreList {
    /// From left to right.
    public var groups: [ChipGroup] {
        switch self {
        case .devices:
            [
                ChipGroup(
                    "Availability", .init("Online", "availability:available"),
                    .init("Offline", "availability:unavailable"), .init("Unknown", "availability:unknown")),
                ChipGroup("Added", .init("Last 7 days", "first_seen:last_7d")),
            ]
        case .alerts:
            [
                ChipGroup(
                    "Status", .init("Open", "status:(pending,escalated)"),
                    .init("Acknowledged", "status:acknowledged"), .init("Resolved", "status:resolved"),
                    none: "All"),
                ChipGroup(
                    "Severity", .init("Critical", "severity:(critical,emergency)"),
                    .init("Warning", "severity:warning"), .init("Info", "severity:info")),
            ]
        case .logs: [ChipGroup("Severity", Self.errors, Self.warnings)]
        case .events:
            [
                ChipGroup(
                    "Severity", .init("High and above", "severity:(High,Critical,Fatal)"),
                    .init("Medium", "severity:Medium"))
            ]
        case .traces:
            [
                ChipGroup("Errors", .init("With errors", "error_count:>0")),
                ChipGroup("Duration", .init("Over 1 second", "duration_ms:>1000")),
            ]
        case .metrics: [ChipGroup("Speed", .init("Slow only", "is_slow:true"))]
        case .flows:
            [
                ChipGroup(
                    "Direction", .init("Inbound", "direction:inbound"), .init("Outbound", "direction:outbound"),
                    .init("Internal", "direction:internal")),
                ChipGroup("Protocol", .init("TCP", "protocol_group:tcp"), .init("UDP", "protocol_group:udp")),
                ChipGroup("Order", .init("Largest first", "sort:bytes_total:desc")),
            ]
        }
    }

    /// What the list starts with, by the title of the group.
    var defaultChoices: [String: String] { self == .alerts ? ["Status": "Open"] : [:] }

    // The filter of the web interface, so that both find the same logs.
    private static let errors = severity(
        "Errors",
        words: ["fatal", "emergency", "alert"] + numbered("fatal") + ["error", "err", "critical"]
            + numbered("error"), numbers: [21, 22, 23, 24, 17, 18, 19, 20])
    private static let warnings = severity(
        "Warnings", words: ["warning", "warn"] + numbered("warn"), numbers: [13, 14, 15, 16])

    private static func severity(_ title: String, words: [String], numbers: [Int]) -> ChipGroup.Choice {
        .init(
            title, "severity:(\(words.joined(separator: ",")))",
            "severity_number:(\(numbers.map(String.init).joined(separator: ",")))", "severity_match:any")
    }

    private static func numbered(_ word: String) -> [String] {
        ["", "2", "3", "4"].map { "severity_number_\(word)\($0)" }
    }
}

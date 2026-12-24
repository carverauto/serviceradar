extension TimeRange? {
    /// The time ranges to choose from. Nil leaves each panel at its own.
    public static var choices: [TimeRange?] { [nil] + TimeRange.allCases }

    public var label: String {
        switch self {
        case nil: "Default time"
        case .lastHour?: "Last hour"
        case .last6Hours?: "Last 6 hours"
        case .last24Hours?: "Last 24 hours"
        case .last7Days?: "Last 7 days"
        case .last30Days?: "Last 30 days"
        }
    }
}

extension DashboardVariable {
    /// The values to choose from. Empty when the user types one.
    public var choices: [String] {
        let values = options.isEmpty && type == .boolean ? ["true", "false"] : options
        if values.isEmpty { return [] }
        // Otherwise nobody could go back to it.
        return defaultValue.isEmpty && !values.contains("") ? [""] + values : values
    }

    /// What the user reads for one of the choices. A query leaves out a filter without a value.
    public static func label(ofChoice value: String) -> String { value.isEmpty ? "All" : value }

    public var isNumber: Bool { type == .integer || type == .number }
}

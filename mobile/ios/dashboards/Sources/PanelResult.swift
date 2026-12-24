import Foundation

public enum TimeRange: String, CaseIterable, Encodable, Sendable {
    case lastHour = "last_1h"
    case last6Hours = "last_6h"
    case last24Hours = "last_24h"
    case last7Days = "last_7d"
    case last30Days = "last_30d"
}

/// What the user chose for a dashboard. Every panel is loaded with it.
public struct PanelInputs: Equatable, Sendable {
    public let folderID: String?
    public internal(set) var variables: [String: String]
    /// Nil keeps the time range of each panel's own query.
    public internal(set) var time: TimeRange?

    /// What the dashboard starts with.
    init(of dashboard: Dashboard) {
        folderID = dashboard.folder?.id
        variables = Dictionary(dashboard.variables.map { ($0.name, $0.defaultValue) }) { first, _ in first }
    }
}

extension PanelInputs: Encodable {
    private enum CodingKeys: String, CodingKey {
        case folderID = "folder"
        case variables, time
    }

    // By hand, so that an absent value is sent as null.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(folderID, forKey: .folderID)
        try container.encode(variables, forKey: .variables)
        try container.encode(time, forKey: .time)
    }
}

/// Why a panel has no data. The message is the server's text for the user.
public struct PanelError: Decodable, Equatable, Sendable {
    public enum Code: String, OpenEnum {
        case forbidden
        case starrocksRequired = "starrocks_required"
        case queryFailed = "query_failed"
        public static let fallback = Self.queryFailed
    }

    public let code: Code
    public let message: String
}

/// The answer for one panel: its data, or why its query failed.
public struct PanelResult: ServerDocument, Equatable {
    public let panelID: String
    public let generatedAt: Date
    public let data: PanelData?
    public let error: PanelError?

    private enum CodingKeys: String, CodingKey {
        case panelID = "panelId"
        case generatedAt, data, error
    }
}

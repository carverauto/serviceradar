import ServiceRadarCore

/// Where a dashboard is shown.
public struct DashboardFolder: Decodable, Equatable, Sendable {
    public let id: String
    @LenientList public var path: [FolderLink]
}

/// An authored dashboard at the folder it was opened from, without the panels' data.
public struct Dashboard: ServerDocument, Equatable {
    public let id: String
    public let title: String
    public let description: String?
    public let isFavorite: Bool
    public let isTemplate: Bool
    public let webPath: String
    public let folder: DashboardFolder?
    @LenientList private var listedVariables: [DashboardVariable]
    /// In stored order. `phoneRows` and `tabletGrid` arrange them.
    @LenientList public var panels: [Panel]

    private enum CodingKeys: String, CodingKey {
        case id, title, description
        case isFavorite = "favorite"
        case isTemplate = "template"
        case webPath, folder, panels
        case listedVariables = "variables"
    }

    /// Of two variables with one name, the first counts.
    public var variables: [DashboardVariable] {
        var names: Set<String> = []
        return listedVariables.filter { names.insert($0.name).inserted }
    }
}

public struct DashboardVariable: Decodable, Equatable, Sendable {
    public enum ValueType: String, OpenEnum {
        case string, integer, number, boolean
        public static let fallback = Self.string
    }

    public let name: String
    public let label: String
    public let type: ValueType
    /// The values to choose from. Empty when any value of the type is allowed.
    @LenientList public var options: [String]
    public let defaultValue: String

    private enum CodingKeys: String, CodingKey {
        case name, label, type, options
        case defaultValue = "default"
    }
}

public struct Panel: Decodable, Equatable, Sendable {
    public let id: String
    public let title: String
    /// The server's name for the type, which can be newer than this app. What to draw
    /// follows from the kind of the panel's data.
    public let type: String
    public internal(set) var layout: PanelLayout

    /// Nil when the panel does not refresh by itself.
    public var refreshSeconds: Int? { refresh.flatMap { $0 > 0 ? $0 : nil } }

    /// Shows one small value, so two of these fit side by side on a phone.
    public var isValue: Bool { type == "stat" || type == "count" }

    private let refresh: Int?

    private enum CodingKeys: String, CodingKey {
        case id, title, type, layout
        case refresh = "refreshSeconds"
    }
}

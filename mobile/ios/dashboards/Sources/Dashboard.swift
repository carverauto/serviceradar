import ServiceRadarCore

/// Where a dashboard is shown.
public struct DashboardFolder: Decodable, Equatable, Sendable {
    public let id: String
    @LenientList public var path: [FolderLink]
}

/// Pictures of a map to draw below the layers of a map panel. `{z}`, `{x}` and `{y}` in the addresses stand for a tile.
/// Both are HTTPS addresses, and the attribution is never blank.
public struct Basemap: Decodable, Equatable, Sendable {
    public let attribution: String
    private let lightUrl: String
    private let darkUrl: String

    private enum CodingKeys: CodingKey { case attribution, lightUrl, darkUrl }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        attribution = try container.decode(String.self, forKey: .attribution)
        lightUrl = try container.decode(String.self, forKey: .lightUrl)
        darkUrl = try container.decode(String.self, forKey: .darkUrl)
        guard !attribution.allSatisfy(\.isWhitespace), Self.isTiles(lightUrl), Self.isTiles(darkUrl) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not safe"))
        }
    }

    public func tiles(isDark: Bool) -> String { isDark ? darkUrl : lightUrl }

    /// HTTPS with a host, and without a user or password in the address.
    private static func isTiles(_ address: String) -> Bool {
        address.wholeMatch(of: /https:\/\/[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?([\/?#]\S*)?/) != nil
    }
}

/// A basemap that is missing a part or is unsafe is no basemap: maps show the app's own outline.
private struct OptionalBasemap: Decodable, Equatable, Sendable {
    let value: Basemap?

    init(from decoder: any Decoder) {
        value = try? Basemap(from: decoder)
    }
}

/// An authored dashboard at the folder it was opened from, or the mobile view of a package. Without the panels' data.
public struct Dashboard: ServerDocument, Equatable {
    /// The document does not say it.
    public internal(set) var type = DashboardType.authored
    public let id: String
    public let title: String
    public let description: String?
    public let isFavorite: Bool
    public let isTemplate: Bool
    public let webPath: String
    public let folder: DashboardFolder?
    @LenientList private var listedVariables: [DashboardVariable]
    @LenientList private var listedPanels: [Panel]
    private let background: OptionalBasemap?

    private enum CodingKeys: String, CodingKey {
        case id, title, description
        case isFavorite = "favorite"
        case isTemplate = "template"
        case webPath, folder
        case listedPanels = "panels"
        case listedVariables = "variables"
        case background = "basemap"
    }

    /// In stored order, the first of each ID. `phoneRows` and `tabletGrid` arrange them.
    public var panels: [Panel] {
        var ids: Set<String> = []
        return listedPanels.filter { ids.insert($0.id).inserted }
    }

    /// Nil when maps have only the app's own outline.
    public var basemap: Basemap? { background?.value }

    /// Of two variables with one name, the first counts.
    public var variables: [DashboardVariable] {
        var names: Set<String> = []
        return listedVariables.filter { names.insert($0.name).inserted }
    }

    /// Whether an open dashboard shows the same with `other`. The title and the favorite are not part of it.
    public func hasSameContent(as other: Dashboard) -> Bool {
        description == other.description && folder == other.folder && variables == other.variables
            && panels == other.panels && basemap == other.basemap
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

    /// A day, the longest the server accepts.
    public static let longestRefresh = 86_400

    /// Nil when the panel does not refresh by itself. At most `longestRefresh`.
    public var refreshSeconds: Int? { refresh.flatMap { $0 > 0 ? min($0, Self.longestRefresh) : nil } }

    /// Shows one small value, so two of these fit side by side on a phone.
    public var isValue: Bool { type == "stat" || type == "count" }

    var isMap: Bool { type == "map" }

    private let refresh: Int?

    private enum CodingKeys: String, CodingKey {
        case id, title, type, layout
        case refresh = "refreshSeconds"
    }

    public static func == (lhs: Panel, rhs: Panel) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.type == rhs.type && lhs.layout == rhs.layout
            && lhs.refreshSeconds == rhs.refreshSeconds
    }
}

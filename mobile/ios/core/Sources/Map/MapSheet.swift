/// What a tap on a row of a layer shows.
public struct MapSheet: Decodable, Equatable, Sendable {
    public let titleField: String?
    public let fields: [String]
    /// Nil also for a type this app does not know.
    public let link: Link?

    /// Where the row leads. `field` holds the ID.
    public struct Link: Decodable, Equatable, Sendable {
        public let type: MapLinkType
        public let field: String
    }

    public init(from decoder: any Decoder) throws {
        let sheet = try decoder.container(keyedBy: LayerKey.self)
        titleField = sheet.optional("title_field")
        fields = sheet.optional("fields") ?? []
        link = sheet.optional("link")
    }
}

public enum MapLinkType: String, Decodable, Sendable {
    case device, alert, dashboard
}

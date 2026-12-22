import ServiceRadarCore

/// One page of the answer to a query.
public struct SRQLResult: ServerDocument, ResultPage, Equatable {
    /// The names in the order the server gives them, or sorted when it gives none.
    public let columns: [String]
    /// The values by name. A row can hold more names than `columns`, such as aliases.
    public let rows: [[String: JSONValue]]
    /// The cursor of the page after this one.
    public let next: String?
    /// What the user has to know to read the rows right, such as data that is out of date.
    public let notice: String?

    private enum CodingKeys: CodingKey { case results, schema, pagination, notice }

    private struct Schema: Decodable {
        let columns: [String]
    }

    private struct Pagination: Decodable {
        let nextCursor: String?
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let results = try container.decode([JSONValue].self, forKey: .results)
        // Entities that are not read from a database have no schema.
        let schema = try container.decodeIfPresent(Schema.self, forKey: .schema)?.columns ?? []
        rows = results.compactMap { Self.row($0, schema: schema) }
        columns = schema.isEmpty ? Set(rows.flatMap(\.keys)).sorted() : schema
        next = try container.decodeIfPresent(Pagination.self, forKey: .pagination)?.nextCursor
        notice = try container.decodeIfPresent(String.self, forKey: .notice)
    }

    /// The rows of a query with one column can be bare values.
    private static func row(_ result: JSONValue, schema: [String]) -> [String: JSONValue]? {
        let only = schema.isEmpty ? "value" : schema.count == 1 ? schema[0] : nil
        if case .object(let fields) = result, schema.count != 1 || fields[schema[0]] != nil { return fields }
        return only.map { [$0: result] }
    }
}

/// Runs SRQL queries on the installation.
public struct SRQLAPI: Sendable {
    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// The page at a cursor, or the first page. All pages of a result need the same query and
    /// limit. Data that needs StarRocks is `rejected` as `starrocks_required` without it.
    public func query(_ query: String, limit: Int = 100, cursor: String? = nil) async throws(APIError) -> SRQLResult {
        let request = Request(query: query, limit: limit, cursor: cursor)
        return try SRQLResult(document: await client.post("/api/query", json: request))
    }

    private struct Request: Encodable {
        let query: String
        let limit: Int
        let cursor: String?
    }
}

import ServiceRadarCore

/// A row of an answer: its values by the names of the database.
public typealias SRQLRow = [String: JSONValue]

/// One page of the answer to a query.
public struct SRQLResult: ServerDocument, ResultPage, Equatable {
    /// The names in the order the server gives them, or sorted when it gives none.
    public let columns: [String]
    /// The values by name. A row can hold more names than `columns`, such as aliases.
    public private(set) var rows: [SRQLRow]
    /// The cursor of the page after this one.
    public private(set) var next: String?
    /// What the user has to know to read the rows right, such as data that is out of date.
    public let notice: String?

    private enum CodingKeys: CodingKey { case results, schema, pagination, notice }

    private struct Schema: Decodable {
        @LenientList var columns: [String]
    }

    private struct Pagination: Decodable {
        let nextCursor: String?
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let results = try container.decode([JSONValue].self, forKey: .results)
        // Entities that are not read from a database have no schema. The rows can be read without
        // it, so one that is malformed counts as none.
        var names: Set<String> = []
        let schema = ((try? container.decode(Schema.self, forKey: .schema))?.columns ?? [])
            .filter { names.insert($0).inserted }
        rows = results.compactMap { Self.row($0, schema: schema) }
        columns = schema.isEmpty ? Set(rows.flatMap(\.keys)).sorted() : schema
        let cursor = (try? container.decode(Pagination.self, forKey: .pagination))?.nextCursor
        next = cursor?.isEmpty == true ? nil : cursor
        notice = try? container.decode(String.self, forKey: .notice)
    }

    /// The page after the user changed something that is on it.
    public func mapRows(_ change: (SRQLRow) -> SRQLRow) -> Self {
        var page = self
        page.rows = rows.map(change)
        return page
    }

    /// The page as the last one, for a query that says itself how many rows it wants.
    public func asLastPage() -> Self {
        var page = self
        page.next = nil
        return page
    }

    /// The rows of a query with one column can be bare values.
    private static func row(_ result: JSONValue, schema: [String]) -> SRQLRow? {
        let only = schema.isEmpty ? "value" : schema.count == 1 ? schema[0] : nil
        if case .object(let fields) = result, schema.count != 1 || fields[schema[0]] != nil { return fields }
        return only.map { [$0: result] }
    }
}

/// Runs SRQL queries on the installation.
public struct SRQLAPI: Sendable {
    private let requests: Requests

    /// Calls `onSessionEnded` before a request throws `APIError.sessionEnded`.
    public init(client: APIClient, onSessionEnded: @escaping @Sendable () -> Void = {}) {
        requests = Requests(client: client, onSessionEnded: onSessionEnded)
    }

    /// The page at a cursor, or the first page. All pages of a result need the same query and
    /// limit. Data that needs StarRocks is `rejected` as `starrocks_required` without it.
    public func query(_ query: String, limit: Int = 100, cursor: String? = nil) async throws(APIError) -> SRQLResult {
        let request = Request(query: query, limit: limit, cursor: cursor)
        return try SRQLResult(document: await requests.post("/api/query", json: request, isRead: true))
    }

    private struct Request: Encodable {
        let query: String
        let limit: Int
        let cursor: String?
    }
}

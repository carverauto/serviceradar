import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// The words of the query language on this installation.
public struct SRQLCatalog: ServerDocument, Equatable {
    struct Entity: Decodable, Equatable, Sendable {
        let fields: [String]
        let values: [String: [String]]

        private enum CodingKeys: CodingKey { case fields, enums }
        private enum FieldKeys: CodingKey { case filter }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fields = try? container.nestedContainer(keyedBy: FieldKeys.self, forKey: .fields)
            self.fields = (try? fields?.decode([String].self, forKey: .filter)) ?? []
            values = (try? container.decode([String: [String]].self, forKey: .enums)) ?? [:]
        }
    }

    let entities: [String: Entity]
    let controlTokens: [String]
}

extension SRQLCatalog {
    public static func load(_ requests: Requests) async throws(APIError) -> Self {
        try Self(document: await requests.get("/api/srql/catalog"))
    }
}

/// What the word at the cursor can become.
public struct Completion: Equatable, Sendable {
    public static let most = 8

    /// In alphabetical order.
    public let words: [String]
    private let start: String.Index
    private let end: String.Index

    public init(_ catalog: SRQLCatalog, _ text: String, at cursor: String.Index) {
        start = text[..<cursor].lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        end = cursor
        let word = String(text[start..<end])
        let all = Self.candidates(catalog, text, word)
        words = Array(
            Set(all.filter { $0.count > word.count && $0.lowercased().hasPrefix(word.lowercased()) })
                .sorted().prefix(Self.most))
    }

    /// The text with one of the words in it, and the place after that word.
    public func applying(_ word: String, to text: String) -> (text: String, cursor: String.Index) {
        let before = String(text[..<start]) + word
        return (before + String(text[end...]), before.endIndex)
    }

    private static func candidates(_ catalog: SRQLCatalog, _ text: String, _ word: String) -> [String] {
        let entity = SRQLText.entity(text).flatMap { catalog.entities[$0] }
        guard let colon = word.firstIndex(of: ":") else {
            // Nothing helps to find a word before its first letter.
            return word.isEmpty
                ? [] : ["in:"] + catalog.controlTokens + (entity?.fields ?? []).map { "\($0):" }
        }
        let field = String(word[..<colon])
        if field.lowercased() == "in" { return catalog.entities.keys.map { "\(field):\($0)" } }
        return (entity?.values[field] ?? []).map { "\(field):\($0)" }
    }
}

import Foundation

/// A query that the user keeps on this device.
public struct SavedQuery: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public fileprivate(set) var name: String
    public fileprivate(set) var text: String
    public fileprivate(set) var created: Date
}

/// The saved queries of an installation, newest first. Each user of it has their own.
public struct SavedQueries: Equatable, Sendable {
    /// The stored document is damaged, or a newer app wrote it. Another save would delete what it has.
    public struct Unreadable: Error {}

    /// So many for each user.
    public static let most = 100
    public static let longestName = 80

    private static let version = 1

    private let user: String
    private var queries: [String: [SavedQuery]] = [:]

    public init(user: String) { self.user = user }

    /// `document` is what `document()` gave before.
    public init(user: String, document: Data) throws(Unreadable) {
        self.user = user
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let content = try? decoder.decode(Document.self, from: document), content.version == Self.version else {
            throw Unreadable()
        }
        queries = content.users
    }

    public func document() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Document(version: Self.version, users: queries))
    }

    private struct Document: Codable {
        let version: Int
        let users: [String: [SavedQuery]]
    }

    public private(set) var all: [SavedQuery] {
        get { queries[user] ?? [] }
        set { queries[user] = newValue }
    }

    /// Nil for a name that cannot be used.
    public static func name(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...longestName).contains(name.count) ? name : nil
    }

    public func named(_ name: String) -> SavedQuery? { all.first { $0.name == name } }

    /// Whether there is room for a query with this name. One that is there is replaced.
    public func hasRoom(for name: String) -> Bool { named(name) != nil || all.count < Self.most }

    /// Takes the place of the query with the same name. Does nothing without room.
    public mutating func save(_ text: String, as name: String, at time: Date) {
        guard hasRoom(for: name) else { return }
        all = [SavedQuery(id: UUID(), name: name, text: text, created: time)] + all.filter { $0.name != name }
    }

    public mutating func delete(_ id: UUID) { all.removeAll { $0.id == id } }

    /// Does nothing when another query has the name.
    public mutating func rename(_ id: UUID, to name: String) {
        guard named(name) == nil, let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].name = name
    }
}

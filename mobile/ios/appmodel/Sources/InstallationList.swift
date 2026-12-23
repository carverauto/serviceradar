import Foundation
import ServiceRadarCore

/// The saved installations. One of them is active, unless there are none.
public struct InstallationList: Equatable, Sendable {
    /// The stored document cannot be read. It is not treated as an empty list: that would
    /// hide the user's installations, and the next save would delete them.
    public struct Unreadable: Error {}

    public private(set) var installations: [Installation] = []
    private var activeID: UUID?

    public var active: Installation? { installations.first { $0.id == activeID } }

    public init() {}

    public func installation(at address: InstallationAddress) -> Installation? {
        installations.first { $0.address == address }
    }

    /// Saves an installation and makes it active. An address that is already saved is only made active.
    mutating func add(_ address: InstallationAddress, at time: Date) -> Installation {
        if let saved = installation(at: address), let selected = select(saved.id, at: time) { return selected }
        let added = Installation(id: UUID(), address: address, lastUsed: time)
        installations.append(added)
        activeID = added.id
        return added
    }

    /// Nil when the installation is not saved.
    mutating func select(_ id: UUID, at time: Date) -> Installation? {
        guard let index = installations.firstIndex(where: { $0.id == id }) else { return nil }
        installations[index].lastUsed = time
        activeID = id
        return installations[index]
    }

    /// The most recently used of the others becomes active when the active one is removed.
    mutating func remove(_ id: UUID) {
        installations.removeAll { $0.id == id }
        if active == nil { activeID = installations.max { $0.lastUsed < $1.lastUsed }?.id }
    }
}

extension InstallationList {
    private static let version = 1

    private struct Document: Codable {
        struct Entry: Codable {
            let id: UUID
            let address: String
            let lastUsed: Date

            enum CodingKeys: String, CodingKey {
                case id, address
                case lastUsed = "last_used"
            }
        }
        let version: Int
        let active: UUID?
        let installations: [Entry]
    }

    init(document: Data) throws(Unreadable) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let content = try? decoder.decode(Document.self, from: document), content.version == Self.version else {
            throw Unreadable()
        }
        for entry in content.installations {
            guard let address = try? InstallationAddress(entry.address), installation(at: address) == nil,
                !installations.contains(where: { $0.id == entry.id })
            else { throw Unreadable() }
            installations.append(Installation(id: entry.id, address: address, lastUsed: entry.lastUsed))
        }
        activeID = content.active
        guard (active == nil) == installations.isEmpty else { throw Unreadable() }
    }

    func document() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(
            Document(
                version: Self.version, active: activeID,
                installations: installations.map {
                    Document.Entry(id: $0.id, address: $0.address.origin, lastUsed: $0.lastUsed)
                }))
    }
}

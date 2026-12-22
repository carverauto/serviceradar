import Foundation
import Observation
import ServiceRadarExplore

/// The saved queries of the user, on this device only.
@MainActor @Observable
public final class SavedQueryStore {
    public enum Answer: Equatable, Sendable {
        case saved
        /// There is a query with this name. The user has to agree to lose it.
        case nameIsTaken
        case nameNotAllowed
        case full
        case notStored
        /// What is stored cannot be read, and another save would delete it.
        case unreadable
    }

    /// Nil before the first look, and when they cannot be read.
    public private(set) var queries: SavedQueries?
    public private(set) var isUnreadable = false

    @ObservationIgnored private let storage: any InstallationStorage
    @ObservationIgnored private let installation: UUID
    @ObservationIgnored private let user: String
    @ObservationIgnored private let now: @Sendable () -> Date

    init(
        storage: any InstallationStorage, installation: UUID, user: String, now: @escaping @Sendable () -> Date
    ) {
        self.storage = storage
        self.installation = installation
        self.user = user
        self.now = now
    }

    /// Reads them, unless they are here.
    public func load() {
        guard queries == nil else { return }
        do {
            let document = try storage.loadSavedQueries(for: installation)
            queries = try document.map { try SavedQueries(user: user, document: $0) } ?? SavedQueries(user: user)
            isUnreadable = false
        } catch {
            isUnreadable = true
        }
    }

    public func save(_ text: String, as typed: String, replacing: Bool = false) -> Answer {
        guard let name = SavedQueries.name(typed) else { return .nameNotAllowed }
        return change { queries in
            if queries.named(name) != nil, !replacing { return .nameIsTaken }
            guard queries.hasRoom(for: name) else { return .full }
            queries.save(text, as: name, at: now())
            return .saved
        }
    }

    public func rename(_ query: SavedQuery, to typed: String) -> Answer {
        guard let name = SavedQueries.name(typed) else { return .nameNotAllowed }
        return change { queries in
            if let other = queries.named(name) { return other.id == query.id ? .saved : .nameIsTaken }
            queries.rename(query.id, to: name)
            return .saved
        }
    }

    @discardableResult
    public func delete(_ query: SavedQuery) -> Answer {
        change { queries in
            queries.delete(query.id)
            return .saved
        }
    }

    /// Gives up queries that cannot be read.
    public func deleteAll() {
        do {
            try storage.deleteSavedQueries(for: installation)
            queries = nil
            load()
        } catch {}
    }

    /// Shows the change only when it is stored.
    private func change(_ edit: (inout SavedQueries) -> Answer) -> Answer {
        load()
        guard var changed = queries else { return .unreadable }
        let answer = edit(&changed)
        guard answer == .saved, changed != queries else { return answer }
        do {
            try storage.saveSavedQueries(changed.document(), for: installation)
            queries = changed
            return .saved
        } catch {
            return .notStored
        }
    }
}

extension SavedQueryStore.Answer {
    /// What the user reads. Nil when it was saved, or when there is something to ask first.
    public var message: String? {
        switch self {
        case .saved, .nameIsTaken: nil
        case .nameNotAllowed: "Enter a name of 1 to \(SavedQueries.longestName) characters."
        case .full: "You have \(SavedQueries.most) saved queries. Delete one to save another."
        case .notStored: "The query could not be saved on this device."
        case .unreadable: "Saved queries cannot be read."
        }
    }
}

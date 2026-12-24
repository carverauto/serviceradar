import Foundation
import ServiceRadarCore

/// Where the app keeps what it needs between launches. None of it may enter a backup:
/// a second device with the same installation ID would share the first one's session.
public protocol InstallationStorage: Sendable {
    /// Nil when nothing was ever saved. Throws when there is a list that cannot be read now.
    func loadList() throws -> Data?
    /// Replaces the whole list or fails.
    func saveList(_ document: Data) throws
    func tokens(for id: UUID) -> any TokenStore
    /// Deletes what the app cached for one installation. Succeeds when there is nothing.
    func deleteData(for id: UUID) throws
    /// Nil when there are none. They outlive a session that ends by itself.
    func loadSavedQueries(for id: UUID) throws -> Data?
    func saveSavedQueries(_ document: Data, for id: UUID) throws
    /// Succeeds when there is nothing.
    func deleteSavedQueries(for id: UUID) throws
    /// Deletes the list, and the tokens, saved queries and cached data of every installation.
    func deleteAll() throws
    /// Deletes the pictures of background maps, which the device keeps for all installations together. Returns when
    /// they are gone.
    func deleteMapTiles() async throws
}

/// The system browser, which shares the user's login with the web.
@MainActor public protocol SignInBrowser {
    /// The address the browser came back with. Nil when the user closed it.
    func open(_ url: URL) async throws -> String?
}

/// Lets the app run on for a short time after it has left the screen, instead of being stopped by the system.
@MainActor public protocol BackgroundTime: Sendable {
    /// Returns what ends it. The system ends it too, after about half a minute.
    func begin() -> @MainActor () -> Void
}

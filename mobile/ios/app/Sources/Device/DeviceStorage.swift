import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarMap

/// Tokens in the Keychain, everything else in files.
struct DeviceStorage: InstallationStorage {
    private let directory = URL.applicationSupportDirectory.appending(path: "Installations")
    private var list: URL { directory.appending(path: "list.json") }
    private let data = URL.cachesDirectory.appending(path: "Installations")

    func loadList() throws -> Data? { try load(list) }

    func saveList(_ document: Data) throws { try save(document, at: list) }

    func loadSavedQueries(for id: UUID) throws -> Data? { try load(savedQueries(id)) }

    func saveSavedQueries(_ document: Data, for id: UUID) throws { try save(document, at: savedQueries(id)) }

    func deleteSavedQueries(for id: UUID) throws { try delete(savedQueries(id)) }

    private func savedQueries(_ id: UUID) -> URL { directory.appending(path: "queries-\(id.uuidString).json") }

    private func load(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func save(_ document: Data, at file: URL) throws {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Covers the files inside, which are replaced on every save.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try document.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func tokens(for id: UUID) -> any TokenStore { KeychainTokenStore(id: id) }

    func deleteData(for id: UUID) throws {
        Task { @MainActor in deleteMapTiles() }
        try delete(data.appending(path: id.uuidString))
    }

    func deleteAll() throws {
        Task { @MainActor in deleteMapTiles() }
        try KeychainTokenStore.deleteAll()
        try delete(data)
        try delete(directory)
    }

    private func delete(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

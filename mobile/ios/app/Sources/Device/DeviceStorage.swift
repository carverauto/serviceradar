import Foundation
import ServiceRadarAppModel
import ServiceRadarCore

/// Tokens in the Keychain, everything else in files.
struct DeviceStorage: InstallationStorage {
    private let directory = URL.applicationSupportDirectory.appending(path: "Installations")
    private var list: URL { directory.appending(path: "list.json") }
    private let data = URL.cachesDirectory.appending(path: "Installations")

    func loadList() throws -> Data? {
        do { return try Data(contentsOf: list) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func saveList(_ document: Data) throws {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Covers the files inside, which are replaced on every save.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try document.write(to: list, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func tokens(for id: UUID) -> any TokenStore { KeychainTokenStore(id: id) }

    func deleteData(for id: UUID) throws { try delete(data.appending(path: id.uuidString)) }

    func deleteAll() throws {
        try KeychainTokenStore.deleteAll()
        try delete(data)
        try delete(directory)
    }

    private func delete(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

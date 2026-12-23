import Foundation

/// A file of `contracts/mobile`, which the server's own code made.
func contract(_ name: String) throws -> Data {
    let file = ProcessInfo.processInfo.environment["CONTRACTS_BUILD_FILE", default: ""]
    return try Data(contentsOf: URL(filePath: file).deletingLastPathComponent().appending(path: name + ".json"))
}

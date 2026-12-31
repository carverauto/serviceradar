import Foundation
import ServiceRadarCore

/// A new installation remains provisional until sign-in succeeds.
public struct Installation: Identifiable, Equatable, Sendable {
    /// Random. The server also gets it at sign-in, to tell this app from the user's other devices.
    public let id: UUID
    public let address: InstallationAddress
    public internal(set) var lastUsed: Date

    /// The host, with the port when it is not the usual one.
    public var name: String { address.name }
}

extension InstallationAddress {
    var name: String { String(origin.dropFirst("https://".count)) }
}

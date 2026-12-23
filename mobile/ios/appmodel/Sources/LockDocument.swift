import Foundation

/// The setting of the lock while it is on, as it is stored.
struct LockDocument: Codable {
    /// There is a setting, so the lock was on.
    static let unreadable = LockDocument(delay: .atOnce, openUntil: nil)

    let delay: LockDelay
    let openUntil: DeviceTime?

    private enum CodingKeys: String, CodingKey {
        case delay = "delay_seconds"
        case openUntil = "open_until"
    }

    init(delay: LockDelay, openUntil: DeviceTime?) {
        self.delay = delay
        self.openUntil = openUntil
    }

    init(document: Data) {
        self = (try? JSONDecoder().decode(LockDocument.self, from: document)) ?? .unreadable
    }

    func document() throws -> Data { try JSONEncoder().encode(self) }
}

/// Compares an installation's API level with the levels this app supports.
public enum APILevelMismatch: Error, Equatable {
    /// The installation is newer than this app understands. The app needs an update.
    case appTooOld
    /// The installation is older than this app supports. The server needs an update.
    case serverTooOld

    private static let supported = 1...1

    /// Nil when the level is supported.
    init?(level: Int) {
        if level > Self.supported.upperBound {
            self = .appTooOld
        } else if level < Self.supported.lowerBound {
            self = .serverTooOld
        } else {
            return nil
        }
    }
}

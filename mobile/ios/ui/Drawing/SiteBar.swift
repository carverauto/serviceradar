/// The devices of a site: one tick for each, or the shares of a bar when there are too many.
public enum SiteBar: Equatable, Sendable {
    /// Offline ones first, then those nobody knows about, then the others.
    case ticks(offline: Int, unknown: Int, online: Int)
    /// Parts of the width.
    case shares(offline: Double, unknown: Double)

    public static let mostTicks = 40

    public init(offline: Int, unknown: Int, online: Int) {
        let all = offline + unknown + online
        if all <= Self.mostTicks {
            self = .ticks(offline: offline, unknown: unknown, online: online)
        } else {
            self = .shares(offline: Double(offline) / Double(all), unknown: Double(unknown) / Double(all))
        }
    }
}

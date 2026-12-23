import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What a port receives or sends. Its counters have other names on other devices.
public enum Traffic: String, CaseIterable, Sendable {
    case received = "In"
    case sent = "Out"

    static let names = zip(received.counters, sent.counters).flatMap { [$0, $1] }

    public var title: String { rawValue }

    /// The first one with rows counts.
    private var counters: [String] {
        switch self {
        case .received: ["ifHCInOctets", "ifInOctets", "network.bytes_recv"]
        case .sent: ["ifHCOutOctets", "ifOutOctets", "network.bytes_sent"]
        }
    }

    /// In bits per second. `rows` are the answer to `PartQuery.traffic`.
    public func samples(_ rows: [SRQLRow]) -> [Sample] {
        let rowsByName = Dictionary(grouping: rows) { $0.text("series") ?? "" }
        let counted = counters.lazy.compactMap { rowsByName[$0] }.first ?? []
        return AlertFacts.values(counted).map { Sample(at: $0.at, value: $0.value.map { $0 * 8 }) }
    }

    /// "603.3 Mbit/s"
    @Sendable public static func text(_ bits: Double) -> String { bitRateText(bits) }
}

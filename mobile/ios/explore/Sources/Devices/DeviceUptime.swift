import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// In which state a device was in the last 7 days.
public struct DeviceUptime: Equatable, Sendable {
    public struct Span: Equatable, Sendable {
        public let standing: DeviceStanding
        public internal(set) var from: Date
        public internal(set) var to: Date

        public var length: TimeInterval { to.timeIntervalSince(from) }
    }

    private static let length: TimeInterval = 7 * 86400

    /// They touch each other, and the last one ends now.
    public let spans: [Span]

    /// `changes` are the rows of `PartQuery.changes`, the newest first. Nil when all of the time is unknown.
    public init?(_ device: SRQLRow, changes: [SRQLRow], now: Date) {
        let start = now - Self.length
        let current = device.time("availability_changed_at").map {
            Span(standing: DeviceStanding(device.text("availability_state")), from: $0, to: now)
        }
        // The server may have older changes than these. Nothing is known then about the time before the last one.
        let isCut = changes.count >= PartQuery.mostChanges
        let earlier = (isCut ? changes.dropLast() : changes[...]).compactMap(Self.closed)
        var spans: [Span] = []
        var end = now
        // From now back to the start. What no span covers is unknown.
        for span in ((current.map { [$0] } ?? []) + earlier).sorted(by: { $0.to > $1.to }) {
            let (from, to) = (max(span.from, start), min(span.to, end))
            guard from < to else { continue }
            if to < end { spans.append(Span(standing: .unknown, from: to, to: end)) }
            spans.append(Span(standing: span.standing, from: from, to: to))
            end = from
        }
        if end > start { spans.append(Span(standing: .unknown, from: start, to: end)) }
        guard spans.contains(where: { $0.standing != .unknown }) else { return nil }
        self.spans = spans.reversed().reduce(into: []) { joined, span in
            if joined.last?.standing == span.standing {
                joined[joined.count - 1].to = span.to
            } else {
                joined.append(span)
            }
        }
    }

    /// The time that ended with a change.
    private static func closed(_ row: SRQLRow) -> Span? {
        guard let from = row.time("from_since"), let to = row.time("changed_at"), from < to else { return nil }
        return Span(standing: DeviceStanding(row.text("from_state")), from: from, to: to)
    }

    private func time(_ standing: DeviceStanding) -> TimeInterval {
        spans.reduce(0) { $0 + ($1.standing == standing ? $1.length : 0) }
    }

    private var isPartlyUnknown: Bool { time(.unknown) >= 60 }

    public var outages: [Span] { spans.filter { $0.standing == .offline } }

    /// "99.8% online in 7 days", or "98.8% online in the known 3 days". Unknown time counts neither way.
    public var title: String {
        let (online, offline) = (time(.online), time(.offline))
        // Cut and not rounded, so that 100 means that there was no outage.
        let share = online + offline > 0 ? (online / (online + offline) * 1000).rounded(.down) / 10 : 100
        let days = isPartlyUnknown ? "the known \(durationText(online + offline))" : "7 days"
        return "\(numberText(share))% online in \(days)"
    }

    /// "1 outage, unknown for 4 days". Nil without either.
    public var detail: String? {
        let count = outages.count
        let parts = [
            count > 0 ? "\(count) \(count == 1 ? "outage" : "outages")" : nil,
            isPartlyUnknown ? "unknown for \(durationText(time(.unknown)))" : nil,
        ].compactMap(\.self)
        return parts.isEmpty ? nil : capitalized(parts.joined(separator: ", "))
    }

    /// For the drawing. The outages have their length beside them.
    public var strip: UptimeStrip {
        UptimeStrip(
            spans.map { span in
                let state: UptimeStrip.State =
                    switch span.standing {
                    case .online: .online
                    case .offline: .offline
                    case .unknown: .unknown
                    }
                return .init(state: state, from: span.from, to: span.to)
            })
    }
}

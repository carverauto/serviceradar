import Foundation

public enum AlertSegment: String, CaseIterable, Sendable {
    case open = "Open"
    case snoozed = "Snoozed"
    case resolved = "Resolved"
}

/// The first page of the tab Alerts: who has which open alert.
public struct AlertsOverview: Equatable, Sendable {
    public struct Group: Equatable, Identifiable, Sendable {
        public let title: String
        public let alerts: [Alert]
        public var id: String { title }
    }

    public struct Count: Equatable, Identifiable, Sendable {
        public let level: Alert.Level
        public let word: String
        public let count: String
        public var id: String { word }
    }

    /// The red band has room for no more.
    private static let mostInBand = 3

    /// Without those that the server cannot tell.
    public let titles: [AlertSegment: String]
    /// The numbers of the server. Empty when the app has all alerts and can count itself.
    public let counts: [Count]
    /// The critical alerts that nobody has.
    public let band: [AlertBand]
    /// For all of them, also those that have no place in the band.
    public let answer: HomeButton
    public let open: [Group]
    public let snoozed: [Group]
    /// The server has more open alerts than these.
    public let hasMore: Bool

    /// Nil before the first answer.
    public init?(_ state: InstallationState, _ context: RowContext) {
        guard let answer = state.open else { return nil }
        let now = context.now
        let snoozed = answer.alerts.filter { $0.isSnoozed(at: now) }
        let open = answer.alerts.filter { !$0.isSnoozed(at: now) }
        let critical = state.unownedCritical(at: now)
        let ids = Set(critical.map(\.id))
        let waiting = open.filter { $0.waits(at: now) && !ids.contains($0.id) }
        let owned = open.filter { $0.status == .acknowledged }
        let me = state.access.email
        band = critical.prefix(Self.mostInBand).map { state.band($0, context) }
        self.answer = .acknowledge(critical.compactMap(AlertLink.init), isAll: !answer.hasMoreCritical)
        // A server that does not know it cannot say what is snoozed.
        let knowsSnoozed = answer.alerts.isEmpty || answer.alerts.contains { $0.row["snooze_until"] != nil }
        titles = [
            .open: "Open \(open.count)\(answer.hasMore ? "+" : "")",
            .snoozed: !knowsSnoozed ? nil : answer.hasMore ? "Snoozed" : "Snoozed \(snoozed.count)",
            .resolved: (["Resolved"] + (state.resolvedCount.map { [context.formats.count($0)] } ?? []))
                .joined(separator: " "),
        ].compactMapValues(\.self)
        counts =
            answer.hasMore
            ? [(Alert.Level.critical, "Critical"), (.warning, "Warning"), (.info, "Info")].compactMap { level, word in
                state.levels[level].map { Count(level: level, word: word, count: context.formats.count($0)) }
            } : []
        func groups(_ groups: (String, [Alert])...) -> [Group] {
            groups.filter { !$1.isEmpty }.map { Group(title: $0, alerts: $1) }
        }
        self.open = groups(
            (
                critical.isEmpty ? "Not acknowledged" : "Also not acknowledged",
                critical.dropFirst(Self.mostInBand) + waiting
            ),
            ("Acknowledged by you", owned.filter { $0.isOwned(by: me) }),
            ("Acknowledged by others", owned.filter { !$0.isOwned(by: me) }))
        self.snoozed = groups(("Snoozed", snoozed))
        hasMore = answer.hasMore
    }
}

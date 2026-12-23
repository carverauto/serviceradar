import Foundation
import Observation
import ServiceRadarExplore

/// The tab Alerts: who has which open alert, the snoozed ones, and what was resolved in the last seven days.
@MainActor @Observable
public final class AlertsScreen: ScreenModel {
    public let board: StateBoard
    public var segment = AlertSegment.open
    public let resolved: ListScreen

    init(source: ExploreSource, board: StateBoard) {
        self.board = board
        var query = ExploreQuery(.alerts)
        query.choose("Resolved", in: "Status")
        query.setTime(.last7Days)
        resolved = ListScreen(.alerts, text: query.text, source: source)
    }

    /// Nil before the first answer.
    public func overview(_ context: RowContext) -> AlertsOverview? { AlertsOverview(board.state, context) }
}

import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// How an action on an alert ended.
public struct AlertResult: Sendable {
    /// The title of the alert.
    public let title: String
    let action: AlertAction
    let answer: Result<AlertChange, APIError>

    /// What the user reads. `name` is the installation's.
    public func message(installation name: String, _ context: RowContext) -> String {
        switch answer {
        case .success(let change): change.message(for: action, context)
        case .failure(let error): action.failure(error, name: name, reason: error.message(for: name))
        }
    }
}

/// An alert, and how the user's last action on it ended.
@MainActor @Observable
public final class AlertScreen: ScreenModel {
    public let id: String
    /// What to show until the alert is here.
    public let title: String
    /// Fails as not found when there is no such alert.
    public let alert: Part<SRQLRow>
    /// Nil while the next action is on its way.
    public internal(set) var result: AlertResult?

    @ObservationIgnored private let source: ExploreSource

    init(_ id: String, title: String, source: ExploreSource) {
        self.id = id
        self.title = title
        self.source = source
        alert = source.row(.alert(id))
    }

    /// As `ListScreen.keepFresh`.
    public func keepFresh() async {
        alert.show()
        await everySecond(source.time) { alert.refreshIfDue() }
    }

    func close() { alert.close() }

    /// The server has a newer state of an alert.
    func changed(_ change: Alert) {
        // A refresh that is on its way may still bring the state from before.
        if change.id == id { alert.replace(change.merged(into: alert.value ?? [:])) }
    }
}

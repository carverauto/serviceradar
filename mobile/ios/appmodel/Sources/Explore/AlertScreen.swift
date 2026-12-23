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

    /// The server did what the user wanted.
    public var isDone: Bool { if case .success(let change) = answer { change.applied } else { false } }

    /// What the user reads. `name` is the installation's.
    public func message(installation name: String, _ context: RowContext) -> String {
        switch answer {
        case .success(let change): change.message(for: action, context)
        case .failure(let error): action.failure(error, name: name, reason: error.message(for: name))
        }
    }
}

/// An alert, what else happened at its time and place, and how the user's last action on it ended.
@MainActor @Observable
public final class AlertScreen: ScreenModel {
    public let id: String
    /// What to show until the alert is here.
    public let title: String
    /// Fails as not found when there is no such alert.
    public let alert: Part<SRQLRow>
    /// Nil until the first part of them is here.
    public private(set) var facts: AlertFacts?
    /// Why a part of the facts is not here.
    public private(set) var factsFailure: APIError?
    public private(set) var isLoadingFacts = false
    /// Nil while the next action is on its way.
    public internal(set) var result: AlertResult?

    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private var factsAskedAt: ContinuousClock.Instant?

    init(_ id: String, title: String, source: ExploreSource) {
        self.id = id
        self.title = title
        self.source = source
        alert = source.row(.alert(id))
    }

    /// Loads the alert, and loads it again as it gets old, until the calling task is cancelled. For use while the
    /// screen is visible.
    public func keepFresh() async {
        alert.show()
        await everySecond(source.time) { alert.refreshIfDue() }
    }

    /// The same for the facts, which need the alert first.
    public func keepFactsFresh(_ access: ExploreAccess) async {
        await everySecond(source.time) {
            guard alert.value != nil else { return }
            if let factsAskedAt, source.time.now() < factsAskedAt + refreshPause(after: factsFailure) { return }
            Task { await loadFacts(access) }
        }
    }

    public func loadFacts(_ access: ExploreAccess) async {
        guard let alert = alert.value.map(Alert.init), !isLoadingFacts else { return }
        factsAskedAt = source.time.now()
        isLoadingFacts = true
        let isFirst = facts == nil
        // What is here stays until all of the next answer is here.
        var next: AlertFacts?
        factsFailure = await source.facts(of: alert, access) {
            next = $0
            if isFirst { facts = $0 }
        }
        facts = next
        isLoadingFacts = false
    }

    /// The server has a newer state of an alert.
    func changed(_ change: Alert) {
        // A refresh that is on its way may still bring the state from before.
        if change.id == id { alert.replace(change.merged(into: alert.value ?? [:])) }
    }
}

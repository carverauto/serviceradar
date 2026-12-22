import Observation
import ServiceRadarCore

/// A dashboard on the screen: what the user chose, and each panel's data for that choice.
///
/// Call `reload` again whenever `inputs` changes. Data for older inputs is never shown.
@MainActor @Observable
public final class OpenDashboard {
    public struct PanelState: Equatable, Sendable {
        /// The last answer for the current inputs.
        public internal(set) var result: PanelResult?
        /// Why the newest load failed. `result` is then from a load before it.
        public internal(set) var failure: APIError?
        public internal(set) var isLoading = false
    }

    public let dashboard: Dashboard
    public private(set) var inputs: PanelInputs
    /// By panel ID. A panel that was not loaded for the current inputs is missing.
    public private(set) var states: [String: PanelState] = [:]

    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private var requests = 0
    /// The requests whose answers are still wanted, by panel ID.
    @ObservationIgnored private var waiting: [String: Set<Int>] = [:]

    public init(_ dashboard: Dashboard, api: DashboardsAPI) {
        self.dashboard = dashboard
        self.api = api
        inputs = PanelInputs(
            folderID: dashboard.folder?.id,
            variables: Dictionary(dashboard.variables.map { ($0.name, $0.defaultValue) }) { first, _ in first },
            time: nil)
    }

    /// Does nothing for a variable the dashboard does not have.
    public func setVariable(_ name: String, to value: String) {
        guard inputs.variables[name] != nil else { return }
        change { $0.variables[name] = value }
    }

    /// Nil goes back to the time range of each panel's own query.
    public func setTimeRange(_ range: TimeRange?) {
        change { $0.time = range }
    }

    /// Loads every panel.
    public func reload() async {
        await withTaskGroup(of: Void.self) { group in
            for panel in dashboard.panels {
                group.addTask { await self.reload(panel) }
            }
        }
    }

    public func reload(_ panel: Panel) async {
        requests += 1
        let request = requests
        waiting[panel.id, default: []].insert(request)
        states[panel.id] = PanelState(result: states[panel.id]?.result, isLoading: true)

        let answer: Result<PanelResult, APIError>
        do {
            answer = .success(try await api.panel(panel.id, of: dashboard.id, inputs: inputs))
        } catch {
            answer = .failure(error)
        }
        // Dropped when the inputs changed or a newer request was answered.
        guard waiting[panel.id]?.remove(request) != nil, var state = states[panel.id] else { return }
        switch answer {
        case .success(let result): state = PanelState(result: result)
        case .failure(.cancelled): break
        case .failure(let error): state.failure = error
        }
        // A request that was given up says nothing, so an older one still counts.
        if answer != .failure(.cancelled) { waiting[panel.id] = waiting[panel.id]?.filter { $0 > request } }
        state.isLoading = waiting[panel.id]?.isEmpty == false
        states[panel.id] = state
    }

    /// Data for the inputs before would be misleading, so it goes at once.
    private func change(_ edit: (inout PanelInputs) -> Void) {
        let before = inputs
        edit(&inputs)
        guard inputs != before else { return }
        states = [:]
        waiting = [:]
    }
}

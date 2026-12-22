import Observation
import ServiceRadarCore

/// A dashboard on the screen: what the user chose, and each panel's data for that choice.
///
/// It loads nothing before the first `reload` or `keepFresh`. Data for older inputs is never shown.
@MainActor @Observable
public final class OpenDashboard {
    public struct PanelState: Equatable, Sendable {
        /// The last answer for the current inputs.
        public internal(set) var result: PanelResult?
        /// Why the newest load failed. `result` is then from a load before it.
        public internal(set) var failure: APIError?
        public internal(set) var isLoading: Bool

        public init(result: PanelResult? = nil, failure: APIError? = nil, isLoading: Bool = false) {
            self.result = result
            self.failure = failure
            self.isLoading = isLoading
        }
    }

    public let dashboard: Dashboard
    public private(set) var inputs: PanelInputs
    /// By panel ID. A panel that was not loaded for the current inputs is missing.
    public private(set) var states: [String: PanelState] = [:]

    @ObservationIgnored private let api: DashboardsAPI
    /// The request of each panel that is loading. They go on when the caller is cancelled.
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let time: ScreenTime
    /// When each panel was loaded last.
    @ObservationIgnored private var loadedAt: [String: ContinuousClock.Instant] = [:]

    public init(_ dashboard: Dashboard, api: DashboardsAPI, time: ScreenTime = .system) {
        self.dashboard = dashboard
        self.api = api
        self.time = time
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

    /// Loads every panel that is not loading already, and waits for all of them.
    public func reload() async {
        for request in dashboard.panels.map(load) { await request.value }
    }

    /// Loads one panel. Waits for the request that is under way instead when there is one.
    public func reload(_ panel: Panel) async {
        await load(panel).value
    }

    /// Loads each panel when its refresh time has come, until the calling task is cancelled. For
    /// use while the dashboard is on the screen. What is missing, or became due before, is loaded
    /// at once.
    public func keepFresh() async {
        for panel in dashboard.panels where loadedAt[panel.id] == nil { load(panel) }
        let panels = dashboard.panels.filter { $0.refreshSeconds != nil }
        while !panels.isEmpty, !Task.isCancelled {
            let now = time.now()
            for panel in panels where wait(for: panel, at: now) <= .zero {
                load(panel)
                loadedAt[panel.id] = now
            }
            guard let next = panels.map({ wait(for: $0, at: now) }).min() else { return }
            // A mistake in the dashboard can ask for more seconds than the clock takes.
            do { try await time.sleep(min(next, .seconds(3600))) } catch { return }
        }
    }

    private func wait(for panel: Panel, at now: ContinuousClock.Instant) -> Duration {
        guard let last = loadedAt[panel.id], let seconds = panel.refreshSeconds else { return .zero }
        var pause = Double(seconds)
        if case .serverUnavailable(let retryAfter?) = states[panel.id]?.failure { pause = max(pause, retryAfter) }
        return last + .seconds(pause) - now
    }

    @discardableResult
    private func load(_ panel: Panel) -> Task<Void, Never> {
        if let request = requests[panel.id] { return request }
        loadedAt[panel.id] = time.now()
        let inputs = inputs
        let last = states[panel.id]?.result
        states[panel.id] = PanelState(result: last, isLoading: true)
        let request = Task {
            let state: PanelState
            do throws(APIError) {
                state = PanelState(result: try await api.panel(panel.id, of: dashboard.id, inputs: inputs))
            } catch {
                state = PanelState(result: last, failure: error)
            }
            // The answer can arrive although the request was cancelled.
            guard !Task.isCancelled else { return }
            requests[panel.id] = nil
            states[panel.id] = state
        }
        requests[panel.id] = request
        return request
    }

    /// Data for the inputs before would be misleading, so it goes at once.
    private func change(_ edit: (inout PanelInputs) -> Void) {
        let before = inputs
        edit(&inputs)
        guard inputs != before else { return }
        for request in requests.values { request.cancel() }
        requests = [:]
        states = [:]
        for panel in dashboard.panels { load(panel) }
    }
}

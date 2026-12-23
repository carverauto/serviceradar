import Foundation
import Observation
import ServiceRadarCore

/// A dashboard on the screen: what the user chose, and each panel's data for that choice.
///
/// It loads nothing before the first `reload` or `keepFresh`. Data for older inputs is never shown.
@MainActor @Observable
public final class OpenDashboard {
    public let dashboard: Dashboard
    public private(set) var inputs: PanelInputs
    /// By panel ID. A panel that was not loaded for the current inputs is missing.
    public private(set) var states: [String: PanelState] = [:]

    @ObservationIgnored private let api: DashboardsAPI
    @ObservationIgnored private let onPanelGone: @MainActor () -> Void
    /// The request of each panel that is loading. They go on when the caller is cancelled.
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let time: ScreenTime
    /// When each panel was loaded last.
    @ObservationIgnored private var loadedAt: [String: ContinuousClock.Instant] = [:]
    /// Until when the server asked each panel to wait, from the moment its answer arrived.
    @ObservationIgnored private var pausedUntil: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var isClosed = false

    /// Calls `onPanelGone` when the server no longer has a panel, because somebody changed the dashboard.
    public init(
        _ dashboard: Dashboard, api: DashboardsAPI, time: ScreenTime = .system,
        onPanelGone: @escaping @MainActor () -> Void = {}
    ) {
        self.dashboard = dashboard
        self.api = api
        self.time = time
        self.onPanelGone = onPanelGone
        inputs = PanelInputs(of: dashboard)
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
        while !panels.isEmpty, !Task.isCancelled, !isClosed {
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

    /// Frees the rows of all maps, which can take much memory. For use when the dashboard leaves the screen;
    /// `keepFresh` loads them again.
    public func dropMaps() {
        for panel in dashboard.panels where panel.isMap {
            requests.removeValue(forKey: panel.id)?.cancel()
            states[panel.id] = nil
            loadedAt[panel.id] = nil
            pausedUntil[panel.id] = nil
        }
    }

    /// Stops every request, and loads nothing more. For use when the dashboard is gone, or when
    /// another definition of it takes its place.
    public func close() {
        isClosed = true
        for request in requests.values { request.cancel() }
        requests = [:]
    }

    private func wait(for panel: Panel, at now: ContinuousClock.Instant) -> Duration {
        guard let last = loadedAt[panel.id], let seconds = panel.refreshSeconds else { return .zero }
        return max(last + .seconds(seconds), pausedUntil[panel.id] ?? last) - now
    }

    @discardableResult
    private func load(_ panel: Panel) -> Task<Void, Never> {
        if let request = requests[panel.id] { return request }
        guard !isClosed else { return Task {} }
        loadedAt[panel.id] = time.now()
        pausedUntil[panel.id] = nil
        let inputs = inputs
        var state = states[panel.id] ?? PanelState()
        state.isLoading = true
        // The failures were about the requests before.
        state.failure = nil
        for id in state.layers.keys { state.layers[id]?.failure = nil }
        states[panel.id] = state
        let request = Task {
            let answer: Result<PanelResult, APIError>
            do throws(APIError) {
                answer = .success(try await api.panel(panel.id, of: dashboard, inputs: inputs))
            } catch {
                answer = .failure(error)
            }
            // The answer can arrive although the request was cancelled.
            guard !Task.isCancelled else { return }
            switch answer {
            case .success(let result):
                await loadLayers(of: panel, result, before: state.layers, inputs)
                guard !Task.isCancelled else { return }
            case .failure(let error): states[panel.id]?.failure = error
            }
            states[panel.id]?.isLoading = false
            pausedUntil[panel.id] = states[panel.id]?.pause.map { time.now() + .seconds($0) }
            requests[panel.id] = nil
            if states[panel.id]?.isGone == true { onPanelGone() }
        }
        requests[panel.id] = request
        return request
    }

    /// Asks for all layers at once. A layer keeps its rows until its answer is here.
    private func loadLayers(
        of panel: Panel, _ result: PanelResult, before: [String: LayerState], _ inputs: PanelInputs
    ) async {
        var layers: [String: LayerState] = [:]
        if case .map(let map)? = result.data {
            for layer in map.drawable {
                let last = before[layer.id].flatMap { $0.drawn.layer == layer ? $0 : nil }
                layers[layer.id] = last ?? LayerState(layer)
                layers[layer.id]?.failure = nil
            }
        }
        states[panel.id] = PanelState(result: result, isLoading: true, layers: layers)
        await withTaskGroup(of: Void.self) { group in
            for id in layers.keys {
                group.addTask { await self.loadLayer(id, of: panel, result.generatedAt, inputs) }
            }
        }
    }

    private func loadLayer(_ id: String, of panel: Panel, _ time: Date, _ inputs: PanelInputs) async {
        let answer: Result<LayerResult, APIError>
        do throws(APIError) {
            answer = .success(try await api.layer(id, of: panel.id, in: dashboard, inputs: inputs))
        } catch {
            answer = .failure(error)
        }
        guard !Task.isCancelled else { return }
        states[panel.id]?.layers[id]?.finish(answer, at: time)
    }

    /// Data for the inputs before would be misleading, so it goes at once.
    private func change(_ edit: (inout PanelInputs) -> Void) {
        guard !isClosed else { return }
        let before = inputs
        edit(&inputs)
        guard inputs != before else { return }
        for request in requests.values { request.cancel() }
        requests = [:]
        states = [:]
        for panel in dashboard.panels { load(panel) }
    }
}

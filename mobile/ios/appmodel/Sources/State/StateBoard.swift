import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// What is known about the installation now. Home, the tab Alerts, the badge and the red bar share it.
@MainActor @Observable
public final class StateBoard: ScreenModel {
    /// What the user sees of it.
    public enum Part: Hashable, Sendable {
        case home, alerts
        /// The badge and the red bar, on all other screens.
        case badge
    }

    public private(set) var state: InstallationState
    /// A request is under way.
    public private(set) var isAsking = false

    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private var askedAt: [Part: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var request: Task<Void, Never>?
    /// Seen by the user while another part was asked for.
    @ObservationIgnored private var next: Part?
    /// What the user did while an answer was on its way, which may be older.
    @ObservationIgnored private var changes: [Alert] = []
    /// How long the server wants to be left alone, also when only a part of the last round failed.
    @ObservationIgnored private var pause = refreshPause(after: nil)

    init(source: ExploreSource, access: StateAccess) {
        self.source = source
        state = InstallationState(access: access)
    }

    /// Asks for the state when it is a minute old, until the calling task is cancelled. For use while the user
    /// sees this part of it.
    public func keepFresh(_ part: Part) async {
        await everySecond(source.time) { if isDue(part) { ask(part) } }
    }

    /// Asks again. What is here stays until the answer comes.
    public func refresh(_ part: Part) async {
        // The answer that is on its way may be older than the wish of the user.
        await request?.value
        ask(part)
        await request?.value
    }

    func show(_ access: StateAccess) {
        if state.access == access { return }
        // The state has gaps where the user may see more than before.
        state = InstallationState(access: access)
        askedAt = [:]
    }

    /// The server has a newer state of an alert.
    func changed(_ alert: Alert) {
        if request != nil { changes.append(alert) }
        state.apply(alert)
    }

    // MARK: Requests

    private func isDue(_ part: Part) -> Bool {
        guard let askedAt = askedAt[part] else { return true }
        return source.time.now() >= askedAt + pause
    }

    private func ask(_ part: Part) {
        guard state.access.hasDevices || state.access.hasAlerts else { return }
        guard request == nil else {
            next = part
            return
        }
        askedAt[part] = source.time.now()
        // Both others have the open alerts too.
        askedAt[.badge] = askedAt[part]
        isAsking = true
        changes = []
        pause = refreshPause(after: nil)
        let access = state.access
        request = Task {
            do throws(APIError) {
                var answer = try await self.answer(to: part)
                answer.failure = nil
                for change in changes { answer.apply(change) }
                // The next round asks for what the user may see now.
                if state.access == access { state = answer }
            } catch {
                pause = max(pause, refreshPause(after: error))
                if state.access == access { state.failure = error }
            }
            request = nil
            isAsking = false
            if let part = next {
                next = nil
                if isDue(part) { ask(part) }
            }
        }
    }

    /// Fails only without the open alerts, or without the number of devices for a user who has no alerts.
    private func answer(to part: Part) async throws(APIError) -> InstallationState {
        var next = state
        let access = state.access
        switch part {
        case .badge: next.open = try openAlerts(await source.answer(.allOpenAlerts, if: access.hasAlerts))
        case .alerts:
            async let open = source.answer(.allOpenAlerts, if: access.hasAlerts)
            async let resolved = source.answer(.resolvedCount, if: access.hasAlerts)
            next.open = try openAlerts(await open)
            next.resolvedCount = known(await resolved).map {
                Counted.read($0.rows, "status", of: "alerts").first?.count ?? 0
            }
            let uids = next.uidsOfCriticalAlerts(at: source.now(), isTaken: false)
            async let levels = source.answer(.alertsBySeverity, if: next.open?.hasMore == true)
            async let devices = source.answer(.devices(uids), if: access.hasDevices && !uids.isEmpty)
            next.levels = Counted.levels(known(await levels)?.rows ?? [])
            next.alertDevices.merge(Self.devices(known(await devices))) { $1 }
        case .home: try await askHome(&next)
        }
        return next
    }

    private func askHome(_ next: inout InstallationState) async throws(APIError) {
        let access = next.access
        async let byAvailability = source.answer(.devicesByAvailability, if: access.hasDevices)
        async let open = source.answer(.allOpenAlerts, if: access.hasAlerts)
        async let last = source.answer(.lastAlerts, if: access.hasAlerts)
        let counted = await byAvailability
        let devices = (access.hasAlerts ? known(counted) : try counted.get()).map { DeviceCounts($0.rows) }
        next.open = try openAlerts(await open)
        let lastAlerts = known(await last)?.rows.map(Alert.init)

        let now = source.now()
        var round = HomeRound(at: now, devices: devices, lastAlerts: lastAlerts)
        let uids = next.uidsOfCriticalAlerts(at: now, isTaken: true)
        let isOffline = access.hasDevices && devices?.offline != 0
        let isCalm = devices.map { $0.offline == 0 && $0.all > 0 } ?? false
        async let bySite = source.answer(.offlineBySite, if: isOffline)
        async let alertDevices = source.answer(.devices(uids), if: access.hasDevices && !uids.isEmpty)
        async let byType = source.answer(.devicesByType, if: isCalm && !next.hasOpenCritical)
        round.outage.bySite = Counted.read(known(await bySite)?.rows ?? [], "tags.site", of: "devices")
            .filter { $0.name != nil }
        next.alertDevices = Self.devices(known(await alertDevices))
        round.byType = Counted.read(known(await byType)?.rows ?? [], "type", of: "devices")

        if isOffline {
            let queries = next.outageQueries(round, at: now)
            async let devices = source.answer(queries.devices)
            async let types = source.answer(queries.types)
            async let sizes = source.answer(queries.sizes)
            round.outage.devices = known(await devices)?.rows.compactMap(DeviceState.init) ?? []
            round.outage.byType = Counted.read(known(await types)?.rows ?? [], "type", of: "devices")
            for site in Counted.read(known(await sizes)?.rows ?? [], "tags.site", of: "devices") {
                if let name = site.name { round.outage.sizes[name] = site.count }
            }
        }
        next.home = round
    }

    /// Nil when the server did not give a part that the others can do without.
    private func known(_ answer: Result<SRQLResult?, APIError>) -> SRQLResult? {
        if case .failure(let error) = answer { pause = max(pause, refreshPause(after: error)) }
        return try? answer.get()
    }

    private func openAlerts(_ answer: Result<SRQLResult?, APIError>) throws(APIError) -> OpenAlerts? {
        try answer.get().map { OpenAlerts(at: source.now(), alerts: $0.rows.map(Alert.init), hasMore: $0.next != nil) }
    }

    private static func devices(_ answer: SRQLResult?) -> [String: DeviceState] {
        let devices = answer?.rows.compactMap(DeviceState.init) ?? []
        return Dictionary(devices.map { ($0.uid, $0) }) { first, _ in first }
    }
}

extension ExploreSource {
    /// Nil without asking when the condition is false.
    nonisolated func answer(_ query: PartQuery, if isNeeded: Bool) async -> Result<SRQLResult?, APIError> {
        await answer(isNeeded ? query : nil)
    }

    nonisolated func answer(_ query: PartQuery?) async -> Result<SRQLResult?, APIError> {
        guard let query else { return .success(nil) }
        do throws(APIError) { return .success(try await srql.query(query.text, limit: query.limit)) } catch {
            return .failure(error)
        }
    }
}
